import SwiftUI

struct ShareScreen: View {
    let code: String
    let folder: Entry?
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) var type
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var root: Entry?
    @State private var rows: [Entry] = []
    @State private var unchecked: Set<String> = []
    @State private var problem: String?
    @State private var loading = true
    @State private var loaded = false
    @State private var target: Int64 = 0
    @State private var refresh = UUID()
    @State private var selectionTick = false
    @State private var linkSaved = false
    @AppStorage("billow.grid") private var grid = false
    private func selectedBytes(_ choices: [Entry]) -> String {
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

    var body: some View {
        let selection = showsSaveBar ? rows.filter { !unchecked.contains($0.id) } : []
        GeometryReader { geometry in
            let inline = type.isAccessibilitySize || verticalSize == .compact || geometry.size.height < 480
            VStack(spacing: 0) {
                fileList(selection, inline: inline)
                if showsSaveBar && !inline { saveBar(selection, inline: false) }
            }
        }
        .background { Color.paper.ignoresSafeArea(.container) }
        .sensoryFeedback(.selection, trigger: selectionTick)
        .sensoryFeedback(.success, trigger: linkSaved)
        .task(id: refresh) {
            guard !loaded || problem != nil else { return }
            loading = true
            problem = nil
            rows = []
            // A previously opened folder can still be unwinding as its replacement starts.
            defer { if !Task.isCancelled { loading = false } }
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
                try Task.checkCancellation()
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

    private func fileList(_ selection: [Entry], inline: Bool) -> some View {
        Column(spacing: 12) {
            PageHead(
                title: root?.name ?? folder?.name ?? L("Shared files"),
                backRowAction: L(drive.index.inbox.contains { $0.code == code } ? "View in inbox" : "Keep link"),
                performBackRowAction: keepLink)
            if loading {
                let count = rows.isEmpty ? "" : " · " + rows.count.formatted(.number.locale(appLocale))
                ProgressMessage(line: L("Loading shared files…") + count)
            }
            if let problem { Problem(message: problem) { refresh = UUID() } }
            if loaded && !loading && problem == nil && rows.isEmpty {
                EmptyShelf(
                    "ShareLink", title: L("This folder is empty"),
                    detail: L("Go back to open another folder or share link."),
                    actionTitle: L("Back"), artwork: "FilesEmpty"
                ) { desk.pop() }
            }
            if !rows.isEmpty {
                selectionTools(selected: selection.count, inline: inline)
                if grid && !type.isAccessibilitySize {
                    let width: CGFloat = type >= .xxLarge ? 180 : 138
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: 12)], spacing: 16) {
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
            if showsSaveBar && inline { saveBar(selection, inline: true) }
        }
    }

    private func selectionTools(selected: Int, inline: Bool) -> some View {
        let all = loaded ? selected == rows.count : rows.allSatisfy { !unchecked.contains($0.id) }
        let title = L(all ? "Deselect all" : "Select all")
        return HStack(spacing: 8) {
            Button {
                unchecked = all ? Set(rows.map(\.id)) : []
                selectionTick.toggle()
            } label: {
                HStack(spacing: 10) {
                    CheckField(selected: all)
                    ZStack(alignment: .leading) {
                        Text(verbatim: L("Deselect all")).opacity(all ? 1 : 0)
                        Text(verbatim: L("Select all")).opacity(all ? 0 : 1)
                    }
                    .font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(BillowPress()).disabled(!loaded)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: loaded ? selectionCount(selected) : ""))
            .foregroundStyle(loaded ? Color.brand : Color.secondaryInk)
            .opacity(loaded ? 1 : 0.65)
            Spacer(minLength: 0)
            if inline && loaded && !type.isAccessibilitySize {
                Text(verbatim: selectionCount(selected))
                    .font(.subheadline.weight(.medium)).monospacedDigit().foregroundStyle(Color.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            }
            if !type.isAccessibilitySize {
                IconAction(glyph: grid ? "List" : "Grid", label: L(grid ? "List view" : "Grid view"), color: .brand) {
                    grid.toggle()
                }
            }
        }
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
    }

    private func saveBar(_ selection: [Entry], inline: Bool) -> some View {
        let destinationLayout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(spacing: 10))
        let summary = totals(selection)
        let save = saveButton(selection)
        let destination = target == 0 ? L("My drive") : drive.inventory?.nodes[target]?.name ?? L("Destination")
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                desk.panel = .destination(
                    FolderPickerRequest(title: L("Save to"), initial: target) { id in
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
            ViewThatFits(in: .horizontal) {
                if (horizontalSize == .regular || inline) && !type.isAccessibilitySize {
                    HStack(spacing: 16) {
                        summary.fixedSize()
                        Spacer(minLength: 0)
                        save.fixedSize(horizontal: true, vertical: false)
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    summary
                    save
                }
            }
            .padding(.top, 12)
        }
        .padding(.horizontal, 16).padding(.bottom, 14)
        .frame(maxWidth: 720)
        .billowFrost(radius: 24)
        .padding(.horizontal, inline ? 0 : 12).padding(.vertical, 6).protectedBar()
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
                desk.notice = error.localizedDescription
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
                        .overlay {
                            outline.strokeBorder(selected ? Color.brand.opacity(0.68) : Color.hairline,
                                                 lineWidth: selected ? 1.5 : 1)
                                .allowsHitTesting(false)
                        }
                        .padding(.bottom, 3)
                    Text(verbatim: item.name).font(.subheadline.weight(.medium))
                        .lineLimit(2, reservesSpace: true).truncationMode(.middle)
                    Text(verbatim: item.displaySize).font(.caption).monospacedDigit()
                        .foregroundStyle(Color.secondaryInk)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(outline)
            }.buttonStyle(BillowPress())
            SelectionControl(selected: selected, name: item.name) { toggle(item) }
                .background(Color.surface.clipShape(RoundedRectangle(cornerRadius: 8)).padding(8))
                .padding(.top, 1).padding(.trailing, 1)
        }
    }
    private func selectionCount(_ selected: Int) -> String {
        let count = selected.formatted(.number.locale(appLocale))
        let total = rows.count.formatted(.number.locale(appLocale))
        return L("Selected") + " " + count + " / " + total
    }
    private func totals(_ selection: [Entry]) -> some View {
        let count = Text(verbatim: selectionCount(selection.count))
            .font(.subheadline.weight(.semibold))
            .contentTransition(reduceMotion ? .identity : .numericText(value: Double(selection.count)))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: selection.count)
        let size = Text(verbatim: selectedBytes(selection)).font(.subheadline.weight(.medium))
        return VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    count.fixedSize()
                    Spacer(minLength: 0)
                    size.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) { count; size }
            }
            Text(verbatim: L("Available") + " · " + drive.availableSpaceLabel)
                .font(.caption).foregroundStyle(Color.secondaryInk)
        }
        .monospacedDigit().fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
    private func saveButton(_ captured: [Entry]) -> some View {
        Button(L("Save selection")) {
            guard loaded, !loading, !captured.isEmpty, !desk.busy else { return }
            let whole = captured.count == rows.count && root?.kind == .folder ? root : nil
            desk.beginSave(captured, parent: target, completeFolder: whole) { confirmed in
                unchecked.formUnion(captured.lazy.map(\.id).filter { confirmed[$0] != nil })
                return false
            }
        }.buttonStyle(BillowButton(primary: true)).disabled(captured.isEmpty || problem != nil || loading || desk.busy)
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
            desk.open(entry, queue: rows.filter { $0.kind != .folder }, parent: target)
        }
    }
}
