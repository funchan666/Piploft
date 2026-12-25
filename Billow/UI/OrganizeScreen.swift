import SwiftUI

struct OrganizeScreen: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive

    var body: some View {
        Column(header: VStack(spacing: 10) {
            ShelfHeader {
                Text(verbatim: L("Organize")).font(.title2.weight(.semibold)).tracking(-0.5)
                    .accessibilityAddTraits(.isHeader)
            }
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
                            actionTitle: L("Link inbox"), artwork: "FilesEmpty"
                        ) { desk.showLinkInbox() }
                    } else {
                        if !report.typeTotals.isEmpty {
                            StorageTypes(totals: report.typeTotals)
                        }
                        StorageCoverage(report: report)
                        RuleButton(title: L("Same-source copies"), glyph: "FileStack",
                                   value: report.groups.count.formatted(.number.locale(appLocale)), showsDivider: false) {
                            desk.push(.storage(.groups))
                        }
                        .padding(.horizontal, 16).billowFrost(radius: 18)
                        VStack(alignment: .leading, spacing: 0) {
                            SectionLine(
                                title: L("Largest files"), action: report.files.count > 5 ? L("View all") : nil
                            ) { desk.push(.storage(.largest)) }
                            if report.files.isEmpty { noRankedFiles }
                            ForEach(report.files.prefix(5)) { item in
                                StorageFileRow(item: item, inventory: inventory, queue: Array(report.files.prefix(5)))
                            }
                        }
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
        VStack(alignment: .leading, spacing: 12) {
            DriveArtworkHeader(artwork: "StorageBox", heading: heading, detail: balance)
            if let used, let capacity, capacity > 0 {
                StorageMeter(used: used, capacity: capacity)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 20) {
                        amount(L("Used"), used).fixedSize()
                        Spacer(minLength: 0)
                        amount(L("Total"), capacity).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        amount(L("Used"), used)
                        amount(L("Total"), capacity)
                    }
                }
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .billowFrost(radius: 24)
    }

    private var heading: some View {
        Text(verbatim: L("Cloud storage")).font(.headline)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var balance: some View {
        if let available {
            AvailableSpace(bytes: available)
        } else {
            Text(verbatim: L("Size unavailable")).font(.subheadline).foregroundStyle(Color.secondaryInk)
        }
    }

    private func amount(_ label: String, _ bytes: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: label).font(.footnote).foregroundStyle(Color.secondaryInk)
            Text(verbatim: bytes.map(formatBytes) ?? L("Size unavailable"))
                .font(.headline).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}

private struct StorageTypes: View {
    let totals: [StorageReport.TypeTotal]
    @EnvironmentObject private var desk: Desk

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLine(title: L("Files by type"))
            Text(verbatim: L("Totals include files with a known size."))
                .font(.footnote).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true).padding(.bottom, 8)
            ForEach(totals, id: \.kind) { total in
                Button { desk.push(.storage(.fileType(total.kind))) } label: {
                    HStack(spacing: 12) {
                        Glyph(name: glyph(total.kind), size: 20).foregroundStyle(Color.brand)
                        let name = Text(verbatim: fileTypeTitle(total.kind) + " · " +
                                        total.count.formatted(.number.locale(appLocale)))
                            .font(.body.weight(.medium))
                        let size = Text(verbatim: total.bytes.map(formatBytes) ?? L("Size unavailable"))
                            .font(.subheadline).monospacedDigit().foregroundStyle(Color.secondaryInk)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) {
                                name.fixedSize()
                                Spacer(minLength: 0)
                                size.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 4) { name; size }
                                .fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.secondaryInk)
                    }
                    .multilineTextAlignment(.leading).padding(.vertical, 10)
                    .frame(minHeight: 52).contentShape(Rectangle())
                }.buttonStyle(BillowPress())
                if total.kind != totals.last?.kind { Hairline().padding(.leading, 32) }
            }
        }
    }

    private func glyph(_ kind: FileKind) -> String {
        switch kind {
        case .video: "Play"
        case .image: "PhotoImport"
        case .document: "Document"
        case .folder: "Folder"
        }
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
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let sizeNote = showSizeNote && report.hasUnknownSizes && !report.files.isEmpty
        if sizeNote || drive.scannedFolders != nil || report.hasUnopenedFolders || drive.scanError != nil {
            VStack(alignment: .leading, spacing: 4) {
                if sizeNote {
                    Text(verbatim: L("Files with an unknown size are left out of the ranking."))
                        .font(.footnote).foregroundStyle(Color.secondaryInk)
                }
                if let count = drive.scannedFolders {
                    let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                        : AnyLayout(HStackLayout(spacing: 10))
                    layout {
                        ProgressMessage(line: L("Folders scanned") + " · " + count.formatted(.number.locale(appLocale)))
                        TextAction(L("Cancel")) { drive.cancelStorageScan() }
                    }
                } else if report.hasUnopenedFolders {
                    Text(verbatim: L("Scan unopened shared folders to include their files and copies."))
                        .font(.footnote).foregroundStyle(Color.secondaryInk)
                    Button(L("Scan shared folders")) { drive.scanSharedFolders() }
                        .buttonStyle(BillowButton(compact: true)).disabled(drive.writing).padding(.top, 6)
                }
                if let message = drive.scanError {
                    Text(verbatim: message).font(.footnote).foregroundStyle(Color.ember)
                }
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
                    StorageCoverage(report: report)
                    if report.files.isEmpty { noRankedFiles }
                    LazyVStack(spacing: 0) {
                        ForEach(report.files) { item in StorageFileRow(item: item, inventory: inventory, queue: report.files) }
                    }
                case .fileType(let kind):
                    StorageCoverage(report: report)
                    let files = report.files.filter { $0.kind == kind }
                    if files.isEmpty { noRankedFiles }
                    LazyVStack(spacing: 0) {
                        ForEach(files) { item in StorageFileRow(item: item, inventory: inventory, queue: files) }
                    }
                case .groups:
                    StorageCoverage(report: report, showSizeNote: false)
                    if report.groups.isEmpty {
                        if drive.scannedFolders == nil {
                            EmptyShelf("FileStack", title: L(report.hasUnopenedFolders ? "No matches" : "No same-source copies"),
                                detail: L("Copies appear here when more than one item has the same share source."),
                                artwork: "CleanShelf")
                        }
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
                            detail: L("This group no longer has multiple copies."), actionTitle: L("Back"),
                            artwork: "CleanShelf") { desk.pop() }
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
            item: item, subtitle: (drive.isLocked(item) ? L("Locked") + " · " : "") + item.displaySize + " · " + path,
            open: {
                if item.kind == .folder {
                    do {
                        guard let id = item.node, let limit = drive.capacity else {
                            throw Issue("Your storage usage could not be confirmed.")
                        }
                        try inventory.destination(id, limit: limit)
                        desk.push(.cloud(id, item.name))
                    } catch { desk.notice = error.localizedDescription }
                } else {
                    desk.open(item, queue: queue.filter { $0.kind != .folder && !drive.isLocked($0) })
                }
            }, trailing: { desk.folderOptions(item, directory: path, requireCopy: requireCopy) },
            optionsLabel: L("More") + " · " + item.name + " · " + path)
    }
}
