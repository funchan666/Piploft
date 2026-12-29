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
            let history = drive.visibleHistory
            let unfinished = Array(history.lazy.filter { !$0.isFinished }.prefix(3))
            let shelf = unfinished.isEmpty ? Array(history.prefix(1)) : unfinished
            if !shelf.isEmpty { WatchShelf(stamps: shelf) }
            inbox
            recentActivity(history: history)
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
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: link.displayName).font(.body.weight(.medium))
                                .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                                Text(verbatim: link.code + " · " + link.added.formatted(date: .abbreviated, time: .omitted))
                                    .font(.caption).lineLimit(1).foregroundStyle(Color.secondaryInk)
                            }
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

    @ViewBuilder private func recentActivity(history: [WatchStamp]) -> some View {
        let saved = drive.recentSaved
        VStack(alignment: .leading, spacing: 0) {
            if saved.isEmpty, history.isEmpty, drive.inventory != nil, drive.error == nil {
                SectionLine(title: L("Recently saved"))
                RuleButton(title: L("Save history"), glyph: "TransferHistory", value: L("No saves yet")) { desk.push(.history(false)) }
                RuleButton(title: L("Watch history"), glyph: "WatchHistory", value: L("No watch history yet"), showsDivider: false) {
                    desk.push(.history(true))
                }
            } else {
                SectionLine(title: L("Recently saved"), action: saved.isEmpty ? nil : L("View all")) {
                    desk.push(.history(false))
                }
                ForEach(saved.prefix(5)) { row in savedRow(row, drive: drive, desk: desk) }
                SavedListStatus(empty: saved.isEmpty, compact: true)
                if history.isEmpty && !saved.isEmpty && drive.journalReadable {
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
                    illustration.frame(minWidth: 88, idealWidth: 104, maxWidth: 104, maxHeight: 92)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                if type.isAccessibilitySize {
                    illustration.frame(width: 100)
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
        BillowIllustration(artwork)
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
            Text(verbatim: L("Cloud storage")).font(.headline)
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

    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .headline) private var headingSize: CGFloat = 16
    @ScaledMetric(relativeTo: .subheadline) private var actionSize: CGFloat = 13.5

    var body: some View {
        let index = stamps.firstIndex { $0.id == selectedID } ?? 0
        let paged = stamps.count > 1 && !type.isAccessibilitySize
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    if paged { controls(index: index) }
                    viewAll.fixedSize()
                }
                VStack(alignment: .leading, spacing: 0) {
                    heading
                    HStack(spacing: 4) {
                        if paged { controls(index: index) }
                        Spacer(minLength: 0)
                        viewAll
                    }
                }
            }.padding(.bottom, 4)
            Group {
                if paged {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 0) {
                            ForEach(stamps) { stamp in
                                WatchRow(stamp: stamp, featured: true) { desk.history(stamp, rows: stamps) }
                                    .containerRelativeFrame(.horizontal)
                            }
                        }.scrollTargetLayout()
                    }
                    .frame(height: 142)
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: $selectedID)
                    .onChange(of: stamps.map(\.id)) { _, ids in
                        if let selectedID, !ids.contains(selectedID) { self.selectedID = ids.first }
                    }
                } else {
                    ForEach(stamps) { stamp in
                        WatchRow(stamp: stamp, featured: true) { desk.history(stamp, rows: stamps) }
                    }
                }
            }
            .background {
                if !type.isAccessibilitySize {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.surface)
                        .shadow(color: scheme == .dark ? .black.opacity(0.42) : Color(billowRGB: 0x182662).opacity(0.08),
                                radius: 12, y: 6)
                }
            }
        }
    }

    private var heading: some View {
        Button { desk.push(.history(true)) } label: {
            Text(verbatim: L(stamps.first?.isFinished == true ? "Watch again" : "Continue watching"))
                .font(.system(size: headingSize, weight: .bold)).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(BillowPress()).accessibilityAddTraits(.isHeader)
        .accessibilityHint(Text(verbatim: L("View all")))
    }

    private var viewAll: some View {
        Button { desk.push(.history(true)) } label: {
            Text(verbatim: L("View all")).font(.system(size: actionSize, weight: .semibold))
                .foregroundStyle(Color.brand).fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(BillowPress())
    }

    private func controls(index: Int) -> some View {
        HStack(spacing: 0) {
            arrow(to: index - 1, forward: false)
            Text(verbatim: (index + 1).formatted(.number.locale(appLocale)) + " / " +
                            stamps.count.formatted(.number.locale(appLocale)))
                .font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(Color.secondaryInk)
                .fixedSize().contentTransition(reduceMotion ? .identity : .numericText(value: Double(index)))
            arrow(to: index + 1, forward: true)
        }
    }

    private func arrow(to index: Int, forward: Bool) -> some View {
        let enabled = stamps.indices.contains(index)
        return Button { move(to: index) } label: {
            Glyph(name: "Back", size: 11, forward: forward).foregroundStyle(Color.brand)
                .frame(width: 24, height: 24).background(Color.brand.opacity(0.09), in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: L(forward ? "Next video" : "Previous video")))
        .disabled(!enabled).opacity(enabled ? 1 : 0.38)
    }

    private func move(to index: Int) {
        guard stamps.indices.contains(index) else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { selectedID = stamps[index].id }
    }
}

private struct WatchCard: View {
    let stamp: WatchStamp
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @ScaledMetric(relativeTo: .subheadline) private var titleSize: CGFloat = 15
    private var hasDuration: Bool { stamp.duration.isFinite && stamp.duration > 0 }
    private var status: String {
        if stamp.isFinished { return L("Watch again") }
        return L("Resume") + " · " + clockLabel(stamp.seconds)
    }

    var body: some View {
        let ink = Color(billowRGB: 0x0E1220)
        FileBadge(item: stamp.thumbnail, gallery: true, previewSize: CGSize(width: 0, height: 142), immersive: true)
            .overlay {
                LinearGradient(colors: [ink.opacity(0.08), ink.opacity(0.34), ink.opacity(0.84)],
                               startPoint: .top, endPoint: .bottom)
            }
            .overlay {
                VStack(spacing: 8) {
                    HStack {
                        Text(verbatim: status).font(.system(size: 10.5, weight: .semibold)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background {
                                Capsule().fill(.ultraThinMaterial)
                                    .environment(\.colorScheme, .dark)
                                    .overlay(Capsule().fill(.black.opacity(opaque ? 0.82 : 0.35)))
                            }
                        Spacer(minLength: 4)
                        if hasDuration {
                            Text(verbatim: clockLabel(stamp.duration)).font(.system(size: 11.5, weight: .medium))
                                .monospacedDigit().fixedSize().foregroundStyle(.white.opacity(0.88))
                                .shadow(color: .black, radius: 2, y: 1)
                        }
                    }
                    Spacer(minLength: 0)
                    HStack(alignment: .bottom, spacing: 12) {
                        Text(verbatim: stamp.name).font(.system(size: min(titleSize, 19), weight: .semibold))
                            .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                        Glyph(name: "Play", size: 14).foregroundStyle(Color(billowRGB: 0x1E2B58))
                            .frame(width: 36, height: 36).background(.white, in: Circle())
                    }
                    if hasDuration || stamp.isFinished {
                        Meter(fraction: stamp.isFinished ? 1 : stamp.seconds / stamp.duration,
                              tint: .white, track: .white.opacity(0.30), height: 3.5)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 12).foregroundStyle(.white)
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct WatchRow: View {
    let stamp: WatchStamp
    var featured = false
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Button(action: open) {
            if featured && !type.isAccessibilitySize {
                WatchCard(stamp: stamp)
            } else {
              let layout = type.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 12))
              layout {
                FileBadge(item: stamp.thumbnail)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: stamp.name).font(.body.weight(.semibold))
                        .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: progressLabel(stamp)).font(.footnote).monospacedDigit()
                        .foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: stamp.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(Color.secondaryInk)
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
        }
        .buttonStyle(BillowPress())
        .accessibilityLabel(Text(verbatim: stamp.name))
        .accessibilityValue(Text(verbatim: progressLabel(stamp)))
    }
}

private func progressLabel(_ stamp: WatchStamp) -> String {
    let seconds = stamp.seconds
    if stamp.isFinished { return L("Watch again") + (stamp.duration > 0 ? " · " + clockLabel(stamp.duration) : "") }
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
    if row.kind == .folder { details.append(L("Folder")) }
    if drive.isLocked(row) { details.append(L("Locked")) }
    if let size = row.size ?? stamp.bytes { details.append(formatBytes(size)) }
    if stamp.date != .distantPast {
        let format = Date.FormatStyle.dateTime.locale(appLocale).month(.abbreviated).day()
        let sameYear = Calendar.current.isDate(stamp.date, equalTo: Date(), toGranularity: .year)
        details.append(stamp.date.formatted(sameYear ? format : format.year()))
    }
    return EntryRow(
        item: row, subtitle: details.isEmpty ? row.displaySize : details.joined(separator: " · "),
        open: { desk.saved(stamp) }, trailing: { desk.folderOptions(row) })
}
@MainActor private func historyEmpty(watch: Bool, compact: Bool = false, desk: Desk) -> some View {
    EmptyShelf(
        watch ? "WatchHistory" : "ShareLink", title: L(watch ? "No watch history yet" : "No saves yet"),
        detail: L(watch ? "Open a media file to resume it here." : "Save a shared file and it will appear here."),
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
            case .all: L("All")
            case .watching: L("In progress")
            case .finished: L("Completed")
            }
        }
    }
    @State private var filter: WatchFilter = .all
    @State private var savedFilter: String = "All"
    private func remove(_ ids: Set<String>) {
        desk.note(L(ids.count == 1 ? "Remove record" : "Clear playback history?"), L("Your files will be kept."), [
            Choice(L("Clear"), destructive: true) {
                desk.panel = nil
                do { try drive.editIndex { $0.watched.removeAll { ids.contains($0.id) } } }
                catch { desk.notice = error.userMessage }
            }, desk.cancel
        ])
    }
    var body: some View {
        Column(header: PageHead(title: L(watch ? "Watch history" : "Save history"))) {
            if watch && !drive.visibleHistory.isEmpty {
                ViewSwitcher(values: WatchFilter.allCases, selection: $filter) { $0.title }
                let visible = drive.visibleHistory.filter(filter.includes)
                if !visible.isEmpty {
                    TextAction(L("Clear records")) { remove(Set(visible.map(\.id))) }
                }
            } else if !watch && !drive.recentSaved.isEmpty {
                ViewSwitcher(values: ["All", "Folders", "Files"], selection: $savedFilter) { L($0) }
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                if watch {
                    let rows = drive.visibleHistory.filter(filter.includes)
                    if !drive.journalReadable, let error = drive.error {
                        FileRetry(message: error) { await drive.refresh() }
                    } else if drive.visibleHistory.isEmpty {
                        historyEmpty(watch: true, desk: desk)
                    } else if rows.isEmpty {
                        EmptyShelf("WatchHistory", title: L("No matches"), compact: true,
                                   actionTitle: L("All"), artwork: "SearchMiss") { filter = .all }
                    }
                    ForEach(rows) { row in
                        HStack {
                            WatchRow(stamp: row) { desk.history(row, rows: rows) }
                            CloseControl(label: L("Remove record")) { remove([row.id]) }
                        }.onRemoveRecordSwipe { remove([row.id]) }
                        Hairline().padding(.leading, 58)
                    }
                } else {
                    let saved = drive.recentSaved.filter { stamp in
                        savedFilter == "All" || (drive.inventory?.nodes[stamp.node]?.kind == .folder) == (savedFilter == "Folders")
                    }
                    SavedListStatus(empty: drive.recentSaved.isEmpty, compact: false)
                    if saved.isEmpty && !drive.recentSaved.isEmpty {
                        EmptyShelf("Search", title: L("No matches"), artwork: "SearchMiss")
                    }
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
                SectionLine(title: L("How to search"))
                Text(verbatim: L("Search by file name, or paste a share link or short code and choose Open share."))
                    .font(.subheadline).foregroundStyle(Color.secondaryInk)
                recentSearches
            } else if submitted != query {
                if let code = Links.code(trim, forInbox: true) {
                    TextAction(L("Open share")) { focus = false; desk.push(.share(code, nil)) }
                }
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
                           detail: L("Enter a file name, share link or short code."), compact: type.isAccessibilitySize, artwork: "SearchEmpty")
            } else {
                SectionLine(title: L("Recent searches"), action: L("Clear"), run: confirmClear)
                ForEach(drive.index.searches, id: \.self) { recentRow($0) }
            }
        }
    }

    private func confirmClear() {
        focus = false
        desk.note(L("Clear recent searches?"), "", [
            Choice(L("Clear"), destructive: true) {
                desk.panel = nil
                do { try drive.editIndex { $0.searches.removeAll() } }
                catch { desk.notice = error.userMessage }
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
        let visibleShared = shared.filter { !drive.blockedShare($0) }
        let showShared = loading || !visibleShared.isEmpty || sharedError != nil || cursor != nil
        let cloudReady = drive.inventory != nil && drive.error == nil && !drive.readingInventory
        if !loading, cloudReady, cloud.isEmpty, local.isEmpty, visibleShared.isEmpty, cursor == nil,
           sharedError == nil, device.error == nil {
            EmptyShelf("Search", title: L("No matches"), detail: L("Try a shorter keyword or check the share code and its expiration."),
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
                    results(visibleShared, source: .shared)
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
        LibraryListing(title: source.title + count, actionTitle: limited ? L("View all") : nil,
                       action: { expanded.insert(source) }) { grid in
            ForEach(items.prefix(limited ? 5 : items.count)) { item in
                result(item, items: items, source: source, grid: grid)
            }
        }
    }

    private func result(_ item: Entry, items: [Entry], source: Source, grid: Bool) -> some View {
        let sharedLink = source == .shared ? item.source : nil
        let local = source == .local ? device.book.files.first(where: { $0.id == item.id }) : nil
        let path = source == .cloud ? drive.inventory?.directoryPath(for: item) : local?.folder ?? source.title
        let locked = source == .cloud && drive.isLocked(item)
        let info = [locked ? L("Locked") : nil, path, item.displaySize].compactMap { $0 }.joined(separator: " · ")
        return LibraryItem(entry: item, grid: grid, subtitle: info, open: {
            focus = false
            if locked { desk.showLocked(); return }
            if let sharedLink, item.kind == .folder || drive.member != true {
                desk.push(.share(sharedLink, nil))
            } else if let node = item.node, item.kind == .folder {
                desk.push(.cloud(node, item.name))
            } else {
                desk.open(item, queue: items.filter { $0.kind != .folder && (source != .cloud || !drive.isLocked($0)) })
            }
        }, optionsGlyph: source == .shared ? "ShareLink" : "More", options: {
            if let sharedLink { desk.push(.share(sharedLink, nil)) }
            else if let local { desk.deviceOptions(local) }
            else if source == .cloud { desk.folderOptions(item, directory: path) }
            else { desk.notice = L("This share is no longer available.") }
        })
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
        do { try drive.recordSearch(text) } catch { desk.notice = error.userMessage }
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
            sharedError = error.userMessage
        }
        loading = false
        paging = false
    }
}
