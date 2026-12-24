import SwiftUI

struct ShareScreen: View {
    let code: String
    let folder: Entry?
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) var type
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var root: Entry?
    @State private var rows: [Entry] = []
    @State private var unchecked: Set<String> = []
    @State private var problem: String?
    @State private var loading = false
    @State private var loaded = false
    @State private var target: Int64 = 0
    @State private var refresh = UUID()
    @AppStorage("billow.grid") private var grid = false
    var choices: [Entry] { rows.filter { !unchecked.contains($0.id) } }
    var selectedBytes: String {
        var seen = Set<String>()
        var bytes: Int64 = 0
        for row in choices {
            guard let key = row.virtual else { return L("Size confirmed on save") }
            if seen.insert(key).inserted {
                guard let n = row.size, let sum = try? Wire.add(bytes, n) else { return L("Size confirmed on save") }
                bytes = sum
            }
        }
        return formatBytes(bytes)
    }
    private var showsSaveBar: Bool { loaded && !rows.isEmpty }
    private var inlineSaveBar: Bool { type.isAccessibilitySize || verticalSize == .compact }

    var body: some View {
        VStack(spacing: 0) {
            fileList
            if showsSaveBar && !inlineSaveBar { saveBar }
        }
        .background { Color.paper.ignoresSafeArea(.container) }
        .task(id: refresh) {
            guard !loaded || problem != nil else { return }
            loading = true
            problem = nil
            rows = []
            defer { loading = false }
            do {
                let entry: Entry
                if let folder {
                    entry = folder
                } else {
                    if let found = try await drive.reader.detail(code, allowCanonicalAlias: true) {
                        entry = found
                    } else if let found = try await drive.reader.fallback(code) {
                        entry = found
                    } else { throw Issue("This share is no longer available.") }
                }
                root = entry
                do { try drive.nameInboxLink(code, title: entry.name) } catch {
                    desk.notice = error.localizedDescription
                }
                var seen = Set<String>()
                var partial: [Entry] = []
                let contents =
                    entry.kind == .folder
                    ? try await drive.reader.children(entry) { chunk in
                        guard !Task.isCancelled else { return }
                        partial += chunk.filter { seen.insert($0.id).inserted }
                        rows = partial
                    } : [entry]
                try Task.checkCancellation()
                root = entry
                rows = contents
                loaded = true
            } catch is CancellationError {} catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private var fileList: some View {
        Column(spacing: 14) {
            PageHead(
                title: root?.name ?? folder?.name ?? L("Shared files"),
                backRowAction: L(drive.index.inbox.contains { $0.code == code } ? "View in inbox" : "Keep link"),
                performBackRowAction: keepLink)
            if loading { ProgressMessage(line: L("Loading shared files…")) }
            if let problem { Problem(message: problem) { refresh = UUID() } }
            if loaded && !loading && problem == nil && rows.isEmpty {
                EmptyShelf(
                    "ShareLink", title: L("This folder is empty"),
                    detail: L("Go back to open another folder or share link."),
                    actionTitle: L("Back")
                ) { desk.pop() }
            }
            if !rows.isEmpty {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Button {
                            if choices.count == rows.count {
                                unchecked = Set(rows.map(\.id))
                            } else {
                                unchecked.removeAll()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                CheckField(selected: choices.count == rows.count)
                                Text(verbatim: L(choices.count == rows.count ? "Deselect all" : "Select all"))
                                    .font(.subheadline.weight(.semibold))
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(!loaded)
                        Spacer()
                        if !type.isAccessibilitySize {
                            IconAction(glyph: grid ? "List" : "Grid", label: L(grid ? "List view" : "Grid view")) {
                                grid.toggle()
                            }
                        }
                    }
                    Hairline()
                }
                if grid && !type.isAccessibilitySize {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 142), spacing: 10)], spacing: 10) {
                        ForEach(rows) { item in tile(item) }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { item in
                            EntryRow(
                                item: item, open: { open(item) }, trailing: { toggle(item) },
                                selected: !unchecked.contains(item.id))
                        }
                    }
                }
            }
            if showsSaveBar && inlineSaveBar { saveBar }
        }
    }

    private var saveBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                desk.panel = .destination(
                    FolderPickerRequest(title: L("Save to"), initial: target) { id in
                        target = id
                        desk.panel = nil
                    })
            } label: {
                HStack(spacing: 8) {
                    Text(verbatim: L("Save to")).foregroundStyle(Color.secondaryInk)
                    Glyph(name: "Folder", size: 16).foregroundStyle(Color.brand)
                    Text(
                        verbatim: target == 0
                            ? L("My drive") : drive.inventory?.nodes[target]?.name ?? L("Destination")
                    )
                    .fontWeight(.semibold).lineLimit(2)
                    Spacer(minLength: 0)
                    Glyph(name: "Back", size: 12, forward: true).foregroundStyle(Color.secondaryInk)
                }.font(.subheadline).multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(
                    Rectangle())
            }.buttonStyle(.plain)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    totals.fixedSize(horizontal: true, vertical: true)
                    Spacer(minLength: 0)
                    saveButton.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 8) {
                    totals
                    saveButton
                }
            }
        }
        .padding(.horizontal, 16).padding(.top, 3).padding(.bottom, 12)
        .frame(maxWidth: 680)
        .controlGlass(in: RoundedRectangle(cornerRadius: 23))
        .padding(.horizontal, 12).padding(.vertical, 6).protectedBar()
    }

    private func keepLink() {
        if drive.index.inbox.contains(where: { $0.code == code }) {
            desk.showLinkInbox()
        } else {
            do { try drive.keepLink(code, sourceTitle: root?.name ?? folder?.name) } catch {
                desk.notice = error.localizedDescription
            }
        }
    }
    private func tile(_ item: Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Button {
                    open(item)
                } label: {
                    FileBadge(item: item).frame(minHeight: 44)
                }
                .buttonStyle(.plain).accessibilityHidden(true)
                Spacer(minLength: 0)
                SelectionControl(selected: !unchecked.contains(item.id), name: item.name) { toggle(item) }
            }
            Button {
                open(item)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: item.name).font(.subheadline.weight(.semibold)).lineLimit(2, reservesSpace: true)
                    Text(verbatim: item.displaySize).font(.caption).monospacedDigit().foregroundStyle(
                        Color.secondaryInk)
                }.frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }.padding(12).background(Color.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.hairline) }
    }
    private var totals: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: L("Selected") + " \(choices.count) · " + selectedBytes).font(.subheadline.weight(.semibold))
            Text(verbatim: L("Available") + " · " + (drive.remaining.map(formatBytes) ?? L("Checking space")))
                .font(.caption).foregroundStyle(Color.secondaryInk)
        }.monospacedDigit()
    }
    private var saveButton: some View {
        Button(L("Save selection")) {
            let captured = choices
            let whole = loaded && captured.count == rows.count && root?.kind == .folder ? root : nil
            desk.beginSave(captured, parent: target, completeFolder: whole) { confirmed in
                for row in captured where confirmed[row.id] != nil { unchecked.insert(row.id) }
                return false
            }
        }.buttonStyle(BillowButton(primary: true)).disabled(choices.isEmpty || problem != nil || loading)
    }
    func toggle(_ entry: Entry) { if !unchecked.insert(entry.id).inserted { unchecked.remove(entry.id) } }
    func open(_ entry: Entry) {
        if entry.kind == .folder {
            guard let key = entry.source else {
                desk.notice = Issue.invalid.localizedDescription
                return
            }
            desk.push(.share(key, entry))
        } else {
            desk.open(entry, queue: rows.filter { $0.kind != .folder }, parent: target)
        }
    }
}
