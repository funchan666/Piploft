import SwiftUI

struct ShareScreen: View {
    let code: String
    let folder: Entry?
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) var type
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var root: Entry?
    @State private var allRows: [Entry] = []
    private var rows: [Entry] {
        guard !drive.index.blocked.isEmpty else { return allRows }
        return allRows.filter { !drive.blockedShare($0) }
    }
    @State private var confirmedIDs = Set<String>()
    @State private var failedIDs = Set<String>()
    @State private var unchecked: Set<String> = []
    @State private var problem: String?
    @State private var loading = true
    @State private var loaded = false
    @State private var target: Int64 = 0
    @State private var refresh = UUID()
    @State private var selectionTick = false
    @State private var linkSaved = false
    @AppStorage("billow.grid") private var grid = false
    private func selectedBytes(_ choices: [Entry]) -> Int64? {
        var seen = Set<String>()
        var bytes: Int64 = 0
        for row in choices {
            guard let key = row.virtual else { return nil }
            if seen.insert(key).inserted {
                guard let n = row.size, let sum = try? Wire.add(bytes, n) else { return nil }
                bytes = sum
            }
        }
        return bytes
    }
    private var blocked: Bool {
        drive.index.isBlocked(code) || (root ?? folder).map(drive.blockedShare) == true
    }
    private var showsSaveBar: Bool { !blocked && loaded && !rows.isEmpty }
    private func metadata(_ item: Entry) -> String {
        let detail = item.kind == .folder && item.size == nil ? L("Folder") : item.displaySize
        if failedIDs.contains(item.id) { return L("Failed") + " · " + detail }
        let saved = confirmedIDs.contains(item.id) || [item.virtual, item.source].compactMap { $0 }.contains {
            drive.inventory?.containsSource($0, folder: item.kind == .folder) == true
        }
        return saved ? L("Saved") + " · " + detail : detail
    }
    private func blockShare() {
        desk.note(L("Block this share?"), L("This link will be blocked for this account on this device. You can unblock it in Help & feedback."), [
            Choice(L("Block share"), destructive: true) {
                desk.panel = nil
                do {
                    try drive.editIndex { $0.block(code, resolved: root ?? folder) }
                    desk.pop()
                    desk.notify(L("Share blocked"))
                } catch { desk.notice = error.userMessage }
            }, desk.cancel
        ])
    }

    var body: some View {
        let selection = showsSaveBar ? rows.filter { !unchecked.contains($0.id) } : []
        GeometryReader { geometry in
            let inline = type >= .xxLarge || verticalSize == .compact || geometry.size.height < 540
            VStack(spacing: 0) {
                if blocked {
                    Column(header: PageHead(title: L("Shared files"))) {
                        EmptyShelf("ShareLink", title: L("Share blocked"), actionTitle: L("Help & feedback"), artwork: "ShareEmpty") {
                            desk.push(.help)
                        }
                    }
                } else { fileList(selection, inline: inline) }
                if showsSaveBar && !inline {
                    saveBar(selection).pinnedFileActions(in: geometry, width: 720)
                }
            }
        }
        .background { Color.paper.ignoresSafeArea(.container) }
        .sensoryFeedback(.selection, trigger: selectionTick)
        .sensoryFeedback(.success, trigger: linkSaved)
        .onChange(of: blocked) { _, value in if !value { refresh = UUID() } }
        .task(id: refresh) {
            guard !blocked, !loaded || problem != nil else { return }
            loading = true
            problem = nil
            allRows = []
            // A previously opened folder can still be unwinding as its replacement starts.
            defer { if !Task.isCancelled { loading = false } }
            do {
                try drive.loadIndexIfNeeded()
                guard !blocked else { return }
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
                try Task.checkCancellation()
                root = entry
                guard !drive.blockedShare(entry) else { return }
                do { try drive.nameInboxLink(code, title: entry.name) } catch {
                    desk.notice = error.userMessage
                }
                var seen = Set<String>()
                var partial: [Entry] = []
                let contents =
                    entry.kind == .folder
                    ? try await drive.reader.children(entry) { chunk in
                        guard !Task.isCancelled else { return }
                        partial += chunk.filter { seen.insert($0.id).inserted }
                        allRows = partial
                    } : [entry]
                try Task.checkCancellation()
                root = entry
                allRows = contents
                loaded = true
                if drive.index.invalidShares?.contains(code) == true { try? drive.editIndex { $0.invalidShares?.remove(code) } }
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                problem = error.userMessage
                if problem == L("This share is no longer available.") || problem == L("This share has expired.") {
                    try? drive.editIndex { $0.invalidShares = ($0.invalidShares ?? []).union([code]) }
                }
            }
        }
    }

    private func fileList(_ selection: [Entry], inline: Bool) -> some View {
        let heading = PageHead(
            title: root?.name ?? folder?.name ?? L("Shared files"),
            backRowAction: L(drive.index.inbox.contains { $0.code == code } ? "View in inbox" : "Keep link"),
            performBackRowAction: keepLink)
        return Column(spacing: 12, header: heading) {
            shareSafetyActions
            if let folder, let names = folder.ancestorNames, !names.isEmpty {
                Text(verbatim: (names + [folder.name]).joined(separator: " / "))
                    .font(.caption).foregroundStyle(Color.secondaryInk).lineLimit(2).truncationMode(.middle)
            }
            if !failedIDs.isEmpty {
                Text(verbatim: L("Some files couldn’t be saved.") + " · \(failedIDs.count)")
                    .foregroundStyle(Color.ember).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.ember.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
            }
            if loading {
                let count = rows.isEmpty ? "" : " · " + rows.count.formatted(.number.locale(appLocale))
                ProgressMessage(line: L("Loading shared files…") + count)
            }
            if let problem {
                if drive.index.invalidShares?.contains(code) == true {
                    ErrorStateView(message: problem, label: L("Open inbox"), action: desk.showLinkInbox)
                } else { Problem(message: problem) { refresh = UUID() } }
            }
            if loaded && !loading && problem == nil && rows.isEmpty {
                EmptyShelf(
                    "ShareLink", title: L("This folder is empty"),
                    detail: L("Go back to open another folder or share link."),
                    actionTitle: L("Back"), artwork: "FilesEmpty"
                ) { desk.pop() }
            }
            if !rows.isEmpty {
                if inline && loaded {
                    Text(verbatim: selectionCount(selection.count))
                        .font(.subheadline.weight(.medium)).monospacedDigit().foregroundStyle(Color.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
                }
                selectionTools(selected: selection.count)
                if grid && !type.isAccessibilitySize {
                    let width: CGFloat = type >= .xxLarge ? 180 : 138
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: 12)], spacing: 16) {
                        ForEach(rows) { item in tile(item) }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { item in
                            EntryRow(
                                item: item, subtitle: metadata(item), open: { open(item) }, trailing: { toggle(item) },
                                selected: !unchecked.contains(item.id))
                        }
                    }
                }
            }
            if showsSaveBar && inline { saveBar(selection) }
        }
    }

    private var shareSafetyActions: some View {
        let report = TextAction(L("Report share")) { desk.contact(.share(code)) }
        let block = TextAction(L("Block share"), color: .ember, blockShare)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                report.fixedSize()
                Spacer(minLength: 0)
                block.fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) { report; block }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func selectionTools(selected: Int) -> some View {
        let all = loaded ? selected == rows.count : rows.allSatisfy { !unchecked.contains($0.id) }
        let title = L(all ? "Deselect all" : "Select all")
        return HStack(spacing: 8) {
            if !type.isAccessibilitySize {
                IconAction(glyph: grid ? "List" : "Grid", label: L(grid ? "List view" : "Grid view"), color: .brand) {
                    grid.toggle()
                }
            }
            Spacer(minLength: 0)
            Button {
                unchecked = all ? Set(rows.map(\.id)) : []
                selectionTick.toggle()
            } label: {
                HStack(spacing: 10) {
                    ZStack(alignment: .leading) {
                        Text(verbatim: L("Deselect all")).opacity(all ? 1 : 0)
                        Text(verbatim: L("Select all")).opacity(all ? 0 : 1)
                    }
                    .font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    CheckField(selected: all).frame(width: 44, height: 44)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(BillowPress()).disabled(!loaded)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: loaded ? selectionCount(selected) : ""))
            .foregroundStyle(loaded ? Color.brand : Color.secondaryInk)
            .opacity(loaded ? 1 : 0.65)
        }
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
    }

    private func saveBar(_ selection: [Entry]) -> some View {
        let size = selectedBytes(selection).map(formatBytes)
        let destinationLayout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(spacing: 10))
        let destination = target == 0 ? L("My drive") : drive.inventory?.nodes[target]?.name ?? L("Destination")
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                desk.panel = .destination(
                    FolderPickerRequest(title: L("Save to"), initial: target) { id in
                        if target != id { failedIDs.removeAll() }
                        target = id
                        desk.panel = nil
                    })
            } label: {
                destinationLayout {
                    Text(verbatim: L("Save to")).foregroundStyle(Color.secondaryInk).layoutPriority(1)
                    HStack(spacing: 8) {
                        Glyph(name: "Folder", size: 17).foregroundStyle(Color.brand)
                        Text(verbatim: destination)
                            .fontWeight(.semibold).lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Glyph(name: "Back", size: 12, forward: true).foregroundStyle(Color.brand)
                    }
                }
                .font(.subheadline).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(BillowPress())
            .accessibilityLabel(Text(verbatim: L("Save to")))
            .accessibilityValue(Text(verbatim: destination))
            Hairline()
            totals(selection, size: size).padding(.vertical, 12)
            saveButton(selection, size: size)
        }
        .fileActionCard(top: 6)
    }

    private func keepLink() {
        if drive.index.inbox.contains(where: { $0.code == code }) {
            desk.showLinkInbox()
        } else {
            do {
                if try drive.keepLink(code, sourceTitle: root?.name ?? folder?.name) {
                    linkSaved.toggle()
                    UIAccessibility.post(notification: .announcement, argument: L("Saved"))
                }
            } catch {
                desk.notice = error.userMessage
            }
        }
    }
    private func tile(_ item: Entry) -> some View {
        let selected = !unchecked.contains(item.id)
        let outline = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return ZStack(alignment: .topTrailing) {
            Button { open(item) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    FileBadge(item: item, gallery: true)
                        .overlay(alignment: .bottom) {
                            outline.strokeBorder(selected ? Color.brand.opacity(0.68) : Color.hairline,
                                                 lineWidth: selected ? 1.5 : 1)
                                .padding(.top, item.kind == .folder ? FileBadge.folderTabHeight : 0)
                                .allowsHitTesting(false)
                        }
                        .padding(.bottom, 3)
                    GridCaption(title: item.name, detail: metadata(item))
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(outline)
            }.buttonStyle(BillowPress())
            SelectionControl(selected: selected, name: item.name) { toggle(item) }
                .background(Color.surface.clipShape(RoundedRectangle(cornerRadius: 8)).padding(8))
                .padding(5)
        }
    }
    private func selectionCount(_ selected: Int) -> String {
        let count = selected.formatted(.number.locale(appLocale))
        let total = rows.count.formatted(.number.locale(appLocale))
        return L("Selected") + " " + count + " / " + total
    }
    private func totals(_ selection: [Entry], size: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SelectionSummary(count: selectionCount(selection.count), size: size ?? L("Size confirmed on save"))
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(selection.count)))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: selection.count)
            Text(verbatim: L("Available") + " · " + drive.availableSpaceLabel)
                .font(.caption).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
    private func saveButton(_ captured: [Entry], size: String?) -> some View {
        let retry = !captured.isEmpty && !failedIDs.isEmpty && Set(captured.map(\.id)).isSubset(of: failedIDs)
        let count = captured.count.formatted(.number.locale(appLocale))
        let action = L(retry ? "Retry remaining" : "Save") + " " + count
        let label = captured.isEmpty ? L("Save selection") : action + (size.map { " · " + $0 } ?? "")
        return Button(label) {
            guard loaded, !loading, !captured.isEmpty, !desk.busy else { return }
            let whole = captured.count == allRows.count && root?.kind == .folder ? root : nil
            desk.beginSave(captured, parent: target, completeFolder: whole) { confirmed in
                let requested = Set(captured.map(\.id))
                let success = Set(confirmed.keys)
                confirmedIDs.formUnion(success)
                failedIDs.subtract(requested)
                failedIDs.formUnion(requested.subtracting(success))
                unchecked.formUnion(success)
                return false
            }
        }
        .buttonStyle(BillowButton(primary: true))
        .disabled(captured.isEmpty || problem != nil || loading || desk.busy)
        .accessibilityIdentifier("share.saveSelection")
    }
    func toggle(_ entry: Entry) {
        if !unchecked.insert(entry.id).inserted { unchecked.remove(entry.id) }
        selectionTick.toggle()
    }
    func open(_ entry: Entry) {
        if entry.kind == .folder {
            guard let key = entry.source else {
                desk.notice = Issue.invalid.localizedDescription
                return
            }
            desk.push(.share(key, entry))
        } else {
            desk.ads.trace("preview_tap", at: .sharePreview, type: 5)
            desk.open(entry, queue: rows.filter { $0.kind != .folder }, parent: target)
        }
    }
}
