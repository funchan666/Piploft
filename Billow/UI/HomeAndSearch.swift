import SwiftUI

struct HomeScreen: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @State private var showAllPins = false

    var body: some View {
        Column(spacing: 20, header: ShelfHeader(showsSearch: true)) {
            // Keep the same route to the drive, even after the first video is played.
            VStack(alignment: .leading, spacing: 16) {
                HomeDrive()
                quickActions
            }
            .padding(16).billowFrost(radius: 26)
            let unfinished = Array(drive.index.watched.lazy.filter { !$0.isFinished }.prefix(3))
            let shelf = unfinished.isEmpty ? Array(drive.index.watched.prefix(1)) : unfinished
            if !shelf.isEmpty { WatchShelf(stamps: shelf) }
            inbox
            recentActivity
        }
    }

    @ViewBuilder private var quickActions: some View {
        if Settings.value("uploadHost") != nil {
            ViewThatFits(in: .horizontal) {
                if !type.isAccessibilitySize {
                    HStack(spacing: 10) { actions(inline: true) }
                }
                VStack(spacing: 8) { actions(inline: false) }
            }
        } else {
            addLink(inline: false)
        }
    }

    @ViewBuilder private func actions(inline: Bool) -> some View {
        Button { desk.push(.upload(0)) } label: {
            HStack(spacing: 8) {
                Glyph(name: "UploadMark", size: 19)
                Text(verbatim: L("Upload files")).fixedSize(horizontal: inline, vertical: true)
            }
        }.buttonStyle(BillowButton(primary: true))
        addLink(inline: inline)
    }

    private func addLink(inline: Bool) -> some View {
        Button { desk.push(.addInboxLink) } label: {
            HStack(spacing: 8) {
                Glyph(name: "ShareLink", size: 18)
                Text(verbatim: L("Add a link")).fixedSize(horizontal: inline, vertical: true)
            }
        }.buttonStyle(BillowButton())
    }

    private var inbox: some View {
        let pins = drive.index.pinnedLinks
        let limited = !showAllPins && pins.count > 3
        let amount = drive.journalReadable ? drive.index.inbox.count.formatted(.number.locale(appLocale)) : ""
        return LazyVStack(alignment: .leading, spacing: 0) {
            if pins.isEmpty {
                RuleButton(title: L("Link inbox"), glyph: "ShareLink", value: amount,
                           showsDivider: false, action: desk.showLinkInbox)
                    .padding(.horizontal, 16).billowFrost(radius: 18)
            } else {
                SectionLine(title: L("Pinned to Home"), action: L("Open inbox"), run: desk.showLinkInbox)
                ForEach(pins.prefix(limited ? 3 : pins.count)) { link in
                    Button { desk.push(.share(link.code, nil)) } label: {
                        HStack(spacing: 12) {
                            Glyph(name: "ShareLink", size: 18).foregroundStyle(Color.brand)
                            Text(verbatim: link.displayName).font(.body.weight(.medium))
                                .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                            Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.secondaryInk)
                        }
                        .padding(.vertical, 8).frame(minHeight: 48).contentShape(Rectangle())
                    }.buttonStyle(BillowPress())
                    Hairline().padding(.leading, 30)
                }
                if limited {
                    TextAction(L("View all") + " · " + pins.count.formatted(.number.locale(appLocale))) {
                        showAllPins = true
                    }
                }
            }
        }
    }

    @ViewBuilder private var recentActivity: some View {
        let saved = drive.recentSaved
        VStack(alignment: .leading, spacing: 0) {
            if saved.isEmpty, drive.index.watched.isEmpty, drive.inventory != nil, drive.error == nil {
                SectionLine(title: L("Your activity"))
                RuleButton(title: L("Save history"), glyph: "FileStack", value: L("No saves yet")) { desk.push(.history(false)) }
                RuleButton(title: L("Watch history"), glyph: "WatchHistory", value: L("No watch history yet"), showsDivider: false) {
                    desk.push(.history(true))
                }
            } else {
                SectionLine(title: L("Recently saved"), action: saved.isEmpty ? nil : L("View all")) {
                    desk.push(.history(false))
                }
                ForEach(saved.prefix(5)) { row in savedRow(row, drive: drive, desk: desk) }
                SavedListStatus(empty: saved.isEmpty, compact: true)
                if drive.index.watched.isEmpty && !saved.isEmpty && drive.journalReadable {
                    RuleButton(title: L("Watch history"), glyph: "WatchHistory", value: L("No watch history yet"),
                               showsDivider: false) { desk.push(.history(true)) }
                        .padding(.top, 12)
                }
            }
        }
    }
}

// Keep the drive shortcut and storage report in the same reading order. Let
// the labels take the full width when a value or translated heading needs it.
struct DriveArtworkHeader<Heading: View, Detail: View>: View {
    let artwork: String
    let heading: Heading
    let detail: Detail
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !type.isAccessibilitySize {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 10) { heading; detail }
                        .fixedSize(horizontal: true, vertical: true)
                    Spacer(minLength: 0)
                    illustration.frame(minWidth: 106, idealWidth: 132, maxWidth: 204, maxHeight: 130)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                if type.isAccessibilitySize {
                    illustration.frame(width: 110)
                    heading
                } else {
                    HStack(spacing: 8) {
                        heading
                        Spacer(minLength: 0)
                        illustration.frame(width: 92)
                    }
                }
                detail
            }
        }
        .frame(maxWidth: .infinity, minHeight: 98, alignment: .leading).multilineTextAlignment(.leading)
    }

    private var illustration: some View {
        Image(decorative: artwork).renderingMode(.original).resizable().scaledToFit().accessibilityHidden(true)
    }
}

private struct HomeDrive: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive

    var body: some View {
        Button { desk.push(.cloud(0, L("My drive"))) } label: {
            VStack(alignment: .leading, spacing: 12) {
                DriveArtworkHeader(artwork: "DriveHarbor", heading: title, detail: balance)
                if let used = drive.inventory?.used, let capacity = drive.capacity, capacity > 0 {
                    StorageMeter(used: used, capacity: capacity)
                }
            }
            .multilineTextAlignment(.leading).contentShape(Rectangle())
        }
        .buttonStyle(BillowPress())
        .accessibilityHint(Text(verbatim: L("Browse files")))
    }

    private var title: some View {
        HStack(spacing: 8) {
            Text(verbatim: L("My drive")).font(.headline)
            Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.brand)
        }
    }

    @ViewBuilder private var balance: some View {
        if let available = drive.remaining {
            AvailableSpace(bytes: available)
        } else if drive.readingInventory {
            HStack(spacing: 8) {
                LoadingGlyph(size: 17)
                Text(verbatim: L("Checking space")).font(.subheadline).foregroundStyle(Color.secondaryInk)
            }
        } else {
            Text(verbatim: L("Browse files")).font(.subheadline.weight(.medium)).foregroundStyle(Color.brand)
        }
    }
}

private struct WatchShelf: View {
    let stamps: [WatchStamp]
    @EnvironmentObject private var desk: Desk
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var type
    @State private var selectedID: String?

    var body: some View {
        let index = stamps.firstIndex { $0.id == selectedID } ?? 0
        let paged = stamps.count > 1 && !type.isAccessibilitySize
        VStack(alignment: .leading, spacing: 0) {
            SectionLine(title: L(stamps.first?.isFinished == true ? "Watch again" : "Continue watching"),
                        action: paged ? nil : L("View all")) { desk.push(.history(true)) }
            if paged {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(stamps) { stamp in
                            WatchRow(stamp: stamp, featured: true) { desk.history(stamp, rows: stamps) }
                                .containerRelativeFrame(.horizontal)
                        }
                    }.scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $selectedID)
                .onChange(of: stamps.map(\.id)) { _, ids in
                    if let selectedID, !ids.contains(selectedID) { self.selectedID = ids.first }
                }
                let history = TextAction(L("View all")) { desk.push(.history(true)) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        history.fixedSize()
                        Spacer(minLength: 0)
                        controls(index: index).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 0) { controls(index: index); history }
                }
            } else {
                ForEach(stamps) { stamp in
                    WatchRow(stamp: stamp, featured: true) { desk.history(stamp, rows: stamps) }
                }
            }
        }
    }

    private func controls(index: Int) -> some View {
        HStack(spacing: 6) {
            IconAction(glyph: "Back", label: L("Previous video"), color: .brand) { move(to: index - 1) }
                .disabled(index == 0).opacity(index == 0 ? 0.4 : 1)
            Text(verbatim: (index + 1).formatted(.number.locale(appLocale)) + " / " +
                            stamps.count.formatted(.number.locale(appLocale)))
                .font(.subheadline).monospacedDigit().foregroundStyle(Color.secondaryInk)
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(index)))
            Button { move(to: index + 1) } label: {
                Glyph(name: "Back", size: 16, forward: true).foregroundStyle(Color.brand)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: L("Next video")))
                .disabled(index + 1 >= stamps.count).opacity(index + 1 >= stamps.count ? 0.4 : 1)
        }
        .controlGlass(in: Capsule())
    }

    private func move(to index: Int) {
        guard stamps.indices.contains(index) else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { selectedID = stamps[index].id }
    }
}

private struct WatchRow: View {
    let stamp: WatchStamp
    var featured = false
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Button(action: open) {
            let layout = type.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                FileBadge(item: stamp.thumbnail, previewSize: featured ? CGSize(width: 88, height: 66) : nil)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: stamp.name).font(.body.weight(.semibold))
                        .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: progressLabel(stamp)).font(.footnote).monospacedDigit()
                        .foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
                    if !stamp.isFinished && stamp.duration > 0 {
                        Meter(fraction: stamp.seconds / stamp.duration).padding(.top, 3)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if !type.isAccessibilitySize {
                    Glyph(name: "Play", size: 18).foregroundStyle(Color.brand)
                        .frame(width: featured ? 36 : 24, height: 36)
                        .background(featured ? Color.tintPaper : Color.clear, in: Circle())
                }
            }
            .padding(.vertical, 12).multilineTextAlignment(.leading).contentShape(Rectangle())
        }
        .buttonStyle(BillowPress())
        .accessibilityLabel(Text(verbatim: stamp.name))
        .accessibilityValue(Text(verbatim: progressLabel(stamp)))
    }
}

private func progressLabel(_ stamp: WatchStamp) -> String {
    let seconds = stamp.seconds
    if stamp.isFinished { return L("Watch again") }
    let duration = stamp.duration > 0 ? " / " + clockLabel(stamp.duration) : ""
    return L("Resume at") + " " + clockLabel(seconds) + duration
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
    if drive.isLocked(row) { details.append(L("Locked")) }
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
        compact: compact, actionTitle: L(watch ? "Browse files" : "Search files"),
        artwork: watch ? "WatchEmpty" : "SaveEmpty"
    ) {
        if watch { desk.push(.cloud(0, L("My drive"))) } else { desk.push(.search) }
    }
}

private struct SavedListStatus: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    let empty: Bool
    let compact: Bool

    var body: some View {
        if drive.inventory == nil && drive.readingInventory {
            ProgressMessage(line: L("Loading files…"))
        } else if drive.error != nil || drive.inventory == nil {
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
                                   actionTitle: L("All videos"), artwork: "SearchMiss") { filter = .all }
                    }
                    ForEach(rows) { row in
                        WatchRow(stamp: row) { desk.history(row, rows: rows) }
                        Hairline().padding(.leading, 58)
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
    private enum Source: Hashable {
        case cloud, local, shared

        var title: String {
            switch self {
            case .cloud: L("My drive")
            case .local: L("On this device")
            case .shared: L("Shared files")
            }
        }
    }
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var device: DeviceLibrary
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: Bool
    @State private var didFocus = false
    @State private var expanded = Set<Source>()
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
        Column(spacing: 16, dismissKeyboard: { focus = false }) {
            PageHead(title: L("Search"), backRowAction: L("Paste")) {
                guard let text = UIPasteboard.general.string,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    focus = true
                    return
                }
                query = text
                focus = true
            }
            searchField
            if trim.isEmpty {
                recentSearches
            } else if submitted != query {
                Button(L("Search files")) { submit() }.buttonStyle(BillowButton(primary: true))
                // Draft text stays on the device until the user actually submits it.
                let keyword = trim
                let suggestions = drive.index.searches.lazy.filter { $0.localizedCaseInsensitiveContains(keyword) }.prefix(5)
                if !suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        SectionLine(title: L("Recent searches"))
                        ForEach(Array(suggestions), id: \.self) { recentRow($0) }
                    }
                }
            } else {
                matches
            }
        }
        .onAppear {
            guard !didFocus else { return }
            didFocus = true
            focus = true
        }
        .onDisappear { focus = false }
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
                    .transition(.opacity)
            }
        }
        .fieldSurface(focused: focus)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focus)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: query.isEmpty)
    }

    private var recentSearches: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if !drive.journalReadable, let error = drive.error {
                FileRetry(message: error) { await drive.refresh() }
            } else if drive.index.searches.isEmpty {
                EmptyShelf("Search", title: L("No recent searches"),
                           detail: L("Start typing a file name."), compact: type.isAccessibilitySize, artwork: "SearchEmpty")
            } else {
                SectionLine(title: L("Recent searches"), action: L("Clear"), run: confirmClear)
                ForEach(drive.index.searches, id: \.self) { recentRow($0) }
            }
        }
    }

    private func confirmClear() {
        focus = false
        desk.note(L("Clear records"), L("Recent searches"), [
            Choice(L("Clear"), destructive: true) {
                desk.panel = nil
                do { try drive.editIndex { $0.searches.removeAll() } }
                catch { desk.notice = error.localizedDescription }
            }, desk.cancel,
        ])
    }

    private func recentRow(_ value: String) -> some View {
        Button {
            query = value
            submit(value)
        } label: {
            HStack(spacing: 12) {
                Glyph(name: "Search", size: 16).foregroundStyle(Color.secondaryInk)
                Text(verbatim: value).font(.body).lineLimit(type.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.secondaryInk)
            }.padding(.vertical, 8).frame(minHeight: 50).contentShape(Rectangle())
        }.buttonStyle(BillowPress())
    }

    @ViewBuilder private var matches: some View {
        let local = device.book.files.map(\.entry).filter { $0.name.localizedCaseInsensitiveContains(trim) }
        let showLocal = !local.isEmpty || device.error != nil
        let showShared = loading || !shared.isEmpty || sharedError != nil || cursor != nil
        let cloudReady = drive.inventory != nil && drive.error == nil && !drive.readingInventory
        if !loading, cloudReady, cloud.isEmpty, local.isEmpty, shared.isEmpty, cursor == nil,
           sharedError == nil, device.error == nil {
            EmptyShelf("Search", title: L("No matches"), detail: L("Try another file name or a shorter keyword."),
                       actionTitle: L("Clear search"), artwork: "SearchMiss") { clearQuery() }
        } else {
            if !cloud.isEmpty || !cloudReady {
                LazyVStack(alignment: .leading, spacing: 0) {
                    results(cloud, source: .cloud, hasNextSection: showLocal || showShared)
                    if drive.readingInventory {
                        ProgressMessage(line: L("Loading files…"))
                    } else if !cloudReady {
                        FileRetry(message: drive.error) { await drive.refresh() }
                    }
                }
            }
            if showLocal {
                LazyVStack(alignment: .leading, spacing: 0) {
                    results(local, source: .local, hasNextSection: showShared)
                    if let issue = device.error {
                        FileRetry(message: issue) { await device.reconnect() }
                    }
                }
            }
            if showShared {
                LazyVStack(alignment: .leading, spacing: 0) {
                    results(shared, source: .shared)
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

    @ViewBuilder private func results(_ items: [Entry], source: Source, hasNextSection: Bool = false) -> some View {
        // A long local match list must leave the other sources within reach.
        let limited = hasNextSection && items.count > 5 && !expanded.contains(source)
        let showCount = !items.isEmpty && (source != .shared || cursor == nil)
        let count = showCount ? " · " + items.count.formatted(.number.locale(appLocale)) : ""
        SectionLine(title: source.title + count, action: limited ? L("View all") : nil) {
            expanded.insert(source)
        }
        ForEach(items.prefix(limited ? 5 : items.count)) { item in
            let sharedLink = source == .shared ? item.source : nil
            let preview = sharedLink != nil && item.kind != .folder && drive.member == true
            let locked = source == .cloud && drive.isLocked(item)
            EntryRow(
                item: item, subtitle: locked ? L("Locked") + " · " + item.displaySize : nil,
                open: {
                    focus = false
                    if let sharedLink, !preview {
                        desk.push(.share(sharedLink, nil))
                    } else if let node = item.node, item.kind == .folder {
                        if source == .cloud && drive.isLocked(item) {
                            desk.notice = L("This file is locked.")
                            return
                        }
                        desk.push(.cloud(node, item.name))
                    } else {
                        desk.open(item, queue: items.filter {
                            $0.kind != .folder && (source != .cloud || !drive.isLocked($0))
                        })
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
        expanded.removeAll()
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
