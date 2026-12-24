import SwiftUI

struct OrganizeScreen: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive

    var body: some View {
        Column(header: ShelfHeader {
            ViewSwitcher(values: OrganizeSection.allCases, selection: $desk.organizeSection) {
                L($0 == .storage ? "Storage" : "Link inbox")
            }
        }) {
            if desk.organizeSection == .inbox {
                LinkInbox()
            } else if desk.tab == .organize {
                StorageContent { inventory, report in
                    StorageUsage(used: inventory.used, available: drive.remaining, capacity: drive.capacity)
                    if inventory.nodes.isEmpty {
                        EmptyShelf(
                            "Organizer", title: L("Your drive is empty"),
                            detail: L("Create a folder or save files from a share."),
                            actionTitle: L("Link inbox")
                        ) { desk.showLinkInbox() }
                    } else {
                        if !report.typeTotals.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                SectionLine(title: L("Files by type"))
                                Text(verbatim: L("Totals include files with a known size."))
                                    .font(.footnote).foregroundStyle(Color.secondaryInk)
                                VStack(spacing: 0) {
                                    ForEach(report.typeTotals, id: \.kind) { total in
                                        let count = total.count.formatted(.number.locale(appLocale))
                                        RuleButton(title: fileTypeTitle(total.kind) + " (" + count + ")",
                                                   value: total.bytes.map(formatBytes) ?? L("Size unavailable"),
                                                   showsDivider: total.kind != report.typeTotals.last?.kind) {
                                            desk.push(.storage(.fileType(total.kind)))
                                        }
                                    }
                                }.padding(.horizontal, 16)
                                    .background(Color.surface, in: RoundedRectangle(cornerRadius: 18))
                            }
                        }
                        RuleButton(title: L("Same-source copies"), value: report.groups.count.formatted(.number.locale(appLocale))) {
                            desk.push(.storage(.groups))
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            SectionLine(
                                title: L("Largest files"), action: report.files.count > 5 ? L("View all") : nil
                            ) { desk.push(.storage(.largest)) }
                            if report.files.isEmpty { noRankedFiles }
                            ForEach(report.files.prefix(5)) { item in
                                StorageFileRow(item: item, inventory: inventory, queue: Array(report.files.prefix(5)))
                            }
                        }
                        StorageCoverage(report: report)
                    }
                }
            }
        }
        .task(id: desk.tab == .organize && desk.organizeSection == .storage && desk.organizePath.isEmpty) {
            if desk.tab == .organize, desk.organizeSection == .storage, desk.organizePath.isEmpty { await drive.refresh() }
        }
        .refreshable { if desk.organizeSection == .storage { await drive.refresh() } }
    }
}

private struct StorageContent<Content: View>: View {
    @EnvironmentObject private var drive: Drive
    let content: (Inventory, StorageReport) -> Content

    init(@ViewBuilder content: @escaping (Inventory, StorageReport) -> Content) {
        self.content = content
    }

    var body: some View {
        if drive.inventory == nil && drive.readingInventory {
            ProgressMessage(line: L("Loading files…"))
        } else if drive.error != nil || drive.inventory == nil {
            FileRetry(message: drive.error) { await drive.refresh() }
        }
        if let inventory = drive.inventory, let report = drive.storageReport {
            content(inventory, report)
        }
    }
}

private struct StorageUsage: View {
    let used: Int64?
    let available: Int64?
    let capacity: Int64?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Glyph(name: "Organizer", size: 18)
                Text(verbatim: L("Cloud storage")).font(.subheadline.weight(.semibold))
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .lastTextBaseline, spacing: 36) { amounts }.fixedSize(horizontal: true, vertical: true)
                VStack(alignment: .leading, spacing: 10) { amounts }
            }
            if let used, let capacity, capacity > 0 {
                Meter(fraction: Double(used) / Double(capacity), tint: .white, track: .white.opacity(0.32))
            }
        }.padding(20).padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(Color.white).background { IndexTabFace(color: .actionFill) }
    }
    @ViewBuilder private var amounts: some View {
        amount(L("Used"), used, prominent: true)
        amount(L("Available"), available, prominent: false)
    }
    private func amount(_ label: String, _ bytes: Int64?, prominent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: label).font(.subheadline)
            Text(verbatim: bytes.map(formatBytes) ?? L("Size unavailable"))
                .font(prominent ? .title.weight(.semibold) : .title3.weight(.medium)).monospacedDigit()
        }.accessibilityElement(children: .combine)
    }
}

private func fileTypeTitle(_ kind: FileKind) -> String {
    switch kind {
    case .video: L("Videos")
    case .image: L("Images")
    case .document: L("Other files")
    case .folder: L("Folder")
    }
}

@MainActor private var noRankedFiles: some View {
    Text(verbatim: L("No files with a reported size yet."))
        .font(.subheadline).foregroundStyle(Color.secondaryInk).padding(.vertical, 8)
}

private struct StorageCoverage: View {
    let report: StorageReport
    var showSizeNote = true
    @EnvironmentObject private var drive: Drive
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showSizeNote && report.hasUnknownSizes && !report.files.isEmpty {
                Text(verbatim: L("Files with an unknown size are left out of the ranking."))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            }
            if let count = drive.scannedFolders {
                ProgressMessage(line: L("Folders scanned") + " · " + count.formatted(.number.locale(appLocale)))
                TextAction(L("Cancel")) { drive.cancelStorageScan() }
            } else if report.hasUnopenedFolders {
                Text(verbatim: L("Scan unopened shared folders to include their files and copies."))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
                TextAction(L("Scan shared folders")) { drive.scanSharedFolders() }
            }
            if let message = drive.scanError {
                Text(verbatim: message).font(.footnote).foregroundStyle(Color.ember)
            }
        }
    }
}

struct StorageListScreen: View {
    let list: StorageList
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @State private var hasAppeared = false
    private var title: String {
        switch list {
        case .largest: L("Largest files")
        case .groups: L("Same-source copies")
        case .copies: L("Compare copies")
        case .fileType(let kind): fileTypeTitle(kind)
        }
    }
    var body: some View {
        Column(spacing: 16) {
            PageHead(title: title)
            StorageContent { inventory, report in
                switch list {
                case .largest:
                    if report.files.isEmpty { noRankedFiles }
                    LazyVStack(spacing: 0) {
                        ForEach(report.files) { item in StorageFileRow(item: item, inventory: inventory, queue: report.files) }
                    }
                    StorageCoverage(report: report)
                case .fileType(let kind):
                    let files = report.files.filter { $0.kind == kind }
                    if files.isEmpty { noRankedFiles }
                    LazyVStack(spacing: 0) {
                        ForEach(files) { item in StorageFileRow(item: item, inventory: inventory, queue: files) }
                    }
                    StorageCoverage(report: report)
                case .groups:
                    if report.groups.isEmpty {
                        EmptyShelf("FileStack", title: L("No same-source copies"),
                            detail: L("Copies appear here when more than one item has the same share source."))
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(report.groups) { group in
                                RuleButton(
                                    title: group.name,
                                    value: L("Copies") + " · " + group.copies.count.formatted(.number.locale(appLocale))
                                ) { desk.push(.storage(.copies(group.id))) }
                            }
                        }
                    }
                    StorageCoverage(report: report, showSizeNote: false)
                case .copies(let source):
                    if let group = report.groups.first(where: { $0.id == source }) {
                        RuleButton(title: L("Source link"), value: source.code) { desk.push(.share(source.code, nil)) }
                        LazyVStack(spacing: 0) {
                            ForEach(group.copies) { item in
                                StorageFileRow(item: item, inventory: inventory, queue: group.copies, requireCopy: true)
                            }
                        }
                    } else {
                        EmptyShelf("FileStack", title: L("No same-source copies"),
                            detail: L("This group no longer has multiple copies."), actionTitle: L("Back")) { desk.pop() }
                    }
                }
            }
        }
        .refreshable { await drive.refresh() }
        .task(id: desk.currentPage == .storage(list)) {
            guard desk.currentPage == .storage(list) else { return }
            let needsRefresh = hasAppeared || drive.inventory == nil
            hasAppeared = true
            if needsRefresh { await drive.refresh() }
        }
    }
}

private struct StorageFileRow: View {
    let item: Entry
    let inventory: Inventory
    let queue: [Entry]
    var requireCopy = false
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive

    var body: some View {
        let path = inventory.directoryPath(for: item)
        EntryRow(
            item: item, subtitle: item.displaySize + " · " + path, open: {
                if item.kind == .folder {
                    do {
                        guard let id = item.node, let limit = drive.capacity else {
                            throw Issue("Your storage usage could not be confirmed.")
                        }
                        try inventory.destination(id, limit: limit)
                        desk.push(.cloud(id, item.name))
                    } catch { desk.notice = error.localizedDescription }
                } else {
                    desk.open(item, queue: queue.filter { $0.kind != .folder })
                }
            }, trailing: { desk.folderOptions(item, directory: path, requireCopy: requireCopy) },
            optionsLabel: L("More") + " · " + item.name + " · " + path)
    }
}
