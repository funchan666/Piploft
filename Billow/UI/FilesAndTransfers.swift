import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private enum FileLocation: CaseIterable, Hashable { case cloud, device }

private enum DirectoryOrder: CaseIterable {
    case original, name, largest

    var title: String {
        switch self {
        case .original: L("Original order")
        case .name: L("File name")
        case .largest: L("Largest first")
        }
    }

    func arrange(_ rows: [Entry]) -> [Entry] {
        switch self {
        case .original: return rows
        case .name:
            return rows.sorted {
                $0.name.compare($1.name, options: [.numeric, .caseInsensitive, .diacriticInsensitive],
                                range: nil, locale: appLocale) == .orderedAscending
            }
        case .largest:
            return rows.sorted { ($0.size ?? -1) > ($1.size ?? -1) }
        }
    }
}

// The pull gesture and the automatic refresh share one result. A late response from
// an older directory revision must not replace the visible rows.
@MainActor
private final class CloudListing: ObservableObject {
    @Published private(set) var rows: [Entry]?
    @Published private(set) var problem: String?
    enum Refresh { case automatic, pull }
    @Published private(set) var loading: Refresh? = .automatic
    private var generation = UUID()

    func load(_ parent: Int64, drive: Drive, pull: Bool = false) async {
        guard !Task.isCancelled, !pull || loading == nil else { return }
        let request = UUID()
        generation = request
        loading = pull ? .pull : .automatic
        problem = nil
        defer { if generation == request { loading = nil } }
        do {
            let entries = try await drive.reader.tree(parent: parent)
            guard !Task.isCancelled, request == generation else { return }
            rows = entries
        } catch {
            guard !Task.isCancelled, request == generation else { return }
            problem = error.userMessage
        }
    }
}

struct FilesScreen: View {
    @EnvironmentObject var desk: Desk
    @State private var location = FileLocation.cloud
    @StateObject private var listing = CloudListing()
    var body: some View {
        Column(header: ShelfHeader(showsSearch: true) {
            ViewSwitcher(values: FileLocation.allCases, selection: $location) {
                L($0 == .cloud ? "My drive" : "On this device")
            }
        }) {
            if location == .cloud {
                CloudDirectory(parent: 0, listing: listing, visible: desk.tab == .files)
            } else {
                LocalDirectory()
            }
        }
        .refreshable {
            if location == .cloud { await listing.load(0, drive: desk.drive, pull: true) }
            else if desk.device.error != nil { await desk.device.reconnect() }
        }
    }
}

struct CloudScreen: View {
    @EnvironmentObject private var drive: Drive
    let parent: Int64
    let title: String
    @StateObject private var listing = CloudListing()
    var body: some View {
        Column(header: PageHead(title: title)) {
            if let inventory = drive.inventory, let row = inventory.nodes[parent] {
                Text(verbatim: inventory.directoryPath(for: row) + " / " + row.name)
                    .font(.footnote).foregroundStyle(Color.secondaryInk).lineLimit(2).truncationMode(.middle)
            }
            CloudDirectory(parent: parent, listing: listing, visible: true)
        }.refreshable { await listing.load(parent, drive: drive, pull: true) }
    }
}

// One view preference for both libraries. Let very large text use the full row
// without overwriting the user's choice for regular sizes.
struct LibraryListing<Rows: View>: View {
    let title: String
    let actionTitle: String?
    let action: () -> Void
    let rows: (Bool) -> Rows
    @AppStorage("billow.library.grid") private var prefersGrid = false
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var layoutTick = false

    init(title: String, actionTitle: String?, action: @escaping () -> Void, @ViewBuilder rows: @escaping (Bool) -> Rows) {
        self.title = title
        self.actionTitle = actionTitle
        self.action = action
        self.rows = rows
    }

    var body: some View {
        let grid = prefersGrid && type < .xxLarge
        let heading = Text(verbatim: title).font(.headline).monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                heading.fixedSize()
                Spacer(minLength: 0)
                tools(expanded: false).fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                heading
                tools(expanded: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .sensoryFeedback(.selection, trigger: layoutTick)

        if grid {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 16, alignment: .topLeading)],
                      alignment: .leading, spacing: 16) {
                rows(true)
            }.padding(.top, 8)
        } else {
            LazyVStack(spacing: 0) { rows(false) }
        }
    }

    private func tools(expanded: Bool) -> some View {
        HStack(spacing: 6) {
            if let actionTitle {
                Button(action: action) {
                    Text(verbatim: actionTitle).fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(BillowButton(compact: true))
                if expanded && type < .xxLarge { Spacer(minLength: 0) }
            }
            if type < .xxLarge {
                IconAction(glyph: prefersGrid ? "List" : "Grid", label: L(prefersGrid ? "List view" : "Grid view")) {
                    prefersGrid.toggle()
                    layoutTick.toggle()
                }
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: layoutTick)
            }
        }
    }
}

struct LibraryItem: View {
    let entry: Entry
    let grid: Bool
    var format: String? = nil
    var subtitle: String? = nil
    let open: () -> Void
    var optionsGlyph = "More"
    var removeBookmark: (() -> Void)? = nil
    let options: () -> Void

    var body: some View {
        if grid {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 8) {
                    FileBadge(item: entry, format: format, gallery: true)
                    GridCaption(title: entry.name, detail: subtitle ?? entry.displaySize, hasAction: true)
                }
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(BillowPress())
            .overlay(alignment: .topTrailing) {
                if let removeBookmark {
                    IconAction(glyph: "FavoriteMark", label: L("Remove bookmark") + " · " + entry.name,
                               color: .brand, action: removeBookmark)
                        .controlGlass(in: Circle(), interactive: true)
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                IconAction(glyph: optionsGlyph, label: L(optionsGlyph == "ShareLink" ? "Open share" : "More") + " · " + entry.name,
                           color: .brand, action: options)
            }
        } else {
            EntryRow(item: entry, format: format, subtitle: subtitle, open: open, trailing: options,
                     optionsLabel: optionsGlyph == "ShareLink" ? L("Open share") : nil, trailingGlyph: optionsGlyph,
                     removeBookmark: removeBookmark)
        }
    }
}

private struct CloudDirectory: View {
    let parent: Int64
    @ObservedObject var listing: CloudListing
    let visible: Bool
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    private var rows: [Entry] { listing.rows ?? [] }
    @State private var retry = 0
    @State private var order: DirectoryOrder = .original

    var body: some View {
        let empty = listing.problem == nil && listing.rows?.isEmpty == true
        VStack(alignment: .leading, spacing: 0) {
            if let used = drive.inventory?.used, let capacity = drive.capacity, used >= capacity {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: L("Cloud storage full")).font(.headline).foregroundStyle(Color.ember)
                    StorageMeter(used: used, capacity: capacity)
                    HStack {
                        if drive.member == false { TextAction(L("Get Plus")) { desk.openPlans() } }
                        Spacer()
                        TextAction(L("Clean up")) { desk.push(.storage(.largest)) }
                    }
                }.padding(14).background(Color.ember.opacity(0.08), in: RoundedRectangle(cornerRadius: 18)).padding(.bottom, 12)
            } else if parent == 0 { storage.padding(.bottom, 12) }
            if empty {
                VStack(spacing: 10) {
                    EmptyShelf(
                        parent == 0 ? "BillowDrive" : "FileStack",
                        title: L(parent == 0 ? "Your drive is empty" : "This folder is empty"),
                        detail: L("Create a folder or save files from a share."), artwork: "FilesEmpty"
                    )
                    actions(compact: false)
                }
                .frame(maxWidth: 332)
                .frame(maxWidth: .infinity)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { actions(compact: true) }
                    VStack(spacing: 10) { actions(compact: false) }
                }
                .padding(.bottom, 18)
                if let issue = listing.problem { Problem(message: issue) { retry += 1 } }
                if listing.loading == .automatic && visible && listing.rows == nil {
                    ProgressMessage(line: L("Loading files…"))
                }
            }
            if !rows.isEmpty {
                let sort = order == .original ? L("Sort by") : L("Sort by") + " · " + order.title
                LibraryListing(title: L(parent == 0 ? "My drive" : "Files") + " · " + rows.count.formatted(.number.locale(appLocale)),
                               actionTitle: rows.count > 1 ? sort : nil, action: chooseOrder) { grid in
                    ForEach(order.arrange(rows)) { row in
                        let details = row.kind == .folder && row.size == nil ? L("Folder") : row.displaySize
                        LibraryItem(entry: row, grid: grid, subtitle: drive.isLocked(row) ? L("Locked") + " · " + details : details,
                                    open: { open(row) }, options: { desk.folderOptions(row) })
                    }
                }
            }
        }.task(id: "\(parent):\(drive.revision):\(retry):\(visible)") {
            guard visible else { return }
            await listing.load(parent, drive: drive)
        }
    }

    private var storage: some View {
        let available = Text(verbatim: L("Available")).font(.subheadline.weight(.medium))
        let amount = Text(verbatim: drive.availableSpaceLabel).font(.title2.weight(.semibold)).tracking(-0.5)
        return VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    available.fixedSize()
                    Spacer(minLength: 0)
                    amount.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) { available; amount }
            }.accessibilityElement(children: .combine)
            if let used = drive.inventory?.used, let capacity = drive.capacity, capacity > 0 {
                StorageMeter(used: used, capacity: capacity)
            }
        }.monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .billowFrost(radius: 20)
    }

    @ViewBuilder private func actions(compact: Bool) -> some View {
        if Settings.value("uploadHost") == nil {
            Text(verbatim: L("Cloud upload is currently unavailable."))
                .font(.subheadline).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: compact, vertical: true)
        } else {
            Button { desk.push(.upload(parent)) } label: {
                HStack(spacing: 8) {
                    Glyph(name: "UploadMark", size: 20)
                    Text(verbatim: L("Upload files")).fixedSize(horizontal: compact, vertical: true)
                }
            }.buttonStyle(BillowButton(primary: true))
        }
        Button(action: createFolder) {
            HStack(spacing: 8) {
                Glyph(name: "Folder", size: 20)
                Text(verbatim: L("New folder")).fixedSize(horizontal: compact, vertical: true)
            }
        }.buttonStyle(BillowButton(primary: Settings.value("uploadHost") == nil))
    }

    private func chooseOrder() {
        desk.note(L("Sort by"), "", DirectoryOrder.allCases.map { option in
            Choice(option.title, selected: option == order) {
                order = option
                desk.panel = nil
            }
        } + [desk.cancel])
    }
    private func createFolder() {
        desk.panel = .name(L("New folder"), "") { name in
            desk.panel = nil
            desk.activity { try await drive.change(.create(name, parent)) }
        }
    }
    private func open(_ row: Entry) {
        if drive.isLocked(row) { desk.showLocked(); return }
        if row.kind == .folder, let id = row.node {
            desk.push(.cloud(id, row.name))
        } else {
            desk.open(row, queue: order.arrange(rows).filter { $0.kind != .folder && !drive.isLocked($0) })
        }
    }
}

final class ExportFile: Identifiable, Sendable {
    let id: UUID
    let url: URL
    private let directory: URL

    init(source: URL, name: String) throws {
        let files = FileManager.default
        let id = UUID()
        self.id = id
        let directory = files.temporaryDirectory.appendingPathComponent("BillowExport-" + id.uuidString, isDirectory: true)
        self.directory = directory
        let reserved = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        let component = name.components(separatedBy: reserved).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var stem = String((component as NSString).deletingPathExtension.prefix(210))
        var ext = (component as NSString).pathExtension
        if ext.isEmpty { ext = source.pathExtension }
        if ext.utf8.count > 32 { ext = "" }
        while stem.utf8.count > 210 { stem.removeLast() }
        if stem.isEmpty { stem = "Billow" }
        url = directory.appendingPathComponent(stem + (ext.isEmpty ? "" : "." + ext), isDirectory: false)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        // The picker exports a copy. A temporary hard link avoids duplicating a large video first.
        do { try files.linkItem(at: source, to: url) }
        catch {
            do { try files.copyItem(at: source, to: url) }
            catch {
                try? files.removeItem(at: directory)
                throw error
            }
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}
struct Exporter: UIViewControllerRepresentable {
    let file: ExportFile
    let finish: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: () -> Void
        init(_ finish: @escaping () -> Void) { self.finish = finish }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish() }
    }
}
struct PickedMedia: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .data) { file in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let copy = dir.appendingPathComponent(file.file.lastPathComponent)
            do { try FileManager.default.copyItem(at: file.file, to: copy) }
            catch { try? FileManager.default.removeItem(at: dir); throw error }
            return PickedMedia(url: copy)
        }
    }
}
struct LocalScreen: View {
    var body: some View {
        Column(header: PageHead(title: L("On this device"))) {
            LocalDirectory()
        }
    }
}
private struct LocalDirectory: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var device: DeviceLibrary
    @State private var importing = false
    @State private var favorites = false
    @State private var photoPicker = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var folder: String?

    private var localFolderPreviews: [String: FolderPreview] {
        var previews: [String: FolderPreview] = [:]
        for file in device.book.files {
            if let name = file.folder {
                previews[name, default: FolderPreview()].include(file.entry, local: !file.package)
            }
        }
        return previews
    }

    var body: some View {
        let items = device.book.files.filter { favorites ? $0.favorite : $0.folder == folder }
        let hasRootEntries = !favorites && folder == nil && (!(device.book.folders ?? []).isEmpty
            || device.book.transfers.contains { $0.state == .failed })
        VStack(alignment: .leading, spacing: 0) {
            if let issue = device.error {
                Problem(message: issue) { desk.activity(message: L("Loading files…")) { await device.reconnect() } }
            }
            let available = DeviceLibrary.space.map { L("Available") + " · " + formatBytes($0.free) }
            if !favorites {
                if let name = folder {
                    HStack {
                        BackAction { folder = nil }
                        Text(verbatim: name).font(.headline).lineLimit(2).truncationMode(.middle)
                    }
                    if let available { SectionLine(title: available) }
                } else {
                    SectionLine(title: available ?? L("On this device"), action: L("New folder")) {
                        desk.panel = .name(L("New folder"), "") { value in
                            desk.panel = nil
                            desk.activity { try device.makeFolder(value) }
                        }
                    }
                    let previews = localFolderPreviews
                    ForEach(device.book.folders ?? [], id: \.self) { name in
                        let preview = previews[name] ?? FolderPreview()
                        let count = preview.count.formatted(.number.locale(appLocale))
                        EntryRow(item: Entry(id: "local-folder:" + name, name: name, kind: .folder),
                                 subtitle: preview.count == 0 ? L("Empty") : L("Folder") + " · " + count,
                                 open: { folder = name }, showsDisclosure: true, localFolder: preview)
                    }
                    ForEach(device.book.transfers.filter { $0.state == .failed }) { row in
                        RuleButton(title: row.source.name, glyph: "Transfer", value: L("Retry"), showsDisclosure: false) {
                            desk.activity { _ = try await device.download(row.source, retry: row.id) }
                        }
                    }
                }
            } else if let available { SectionLine(title: available) }
            if items.contains(where: { $0.entry.canExportMedia }) {
                TextAction(L("Play all")) { desk.playAll(items.map(\.entry)) }
            }
            if items.isEmpty && device.error == nil && !favorites && device.book.files.contains(where: \.favorite) {
                TextAction(L("Bookmarks")) { favorites = true }
            }
            if items.isEmpty && !hasRootEntries && device.error == nil {
                if favorites {
                    EmptyShelf(
                        "FavoriteMark", title: L("No bookmarks yet"),
                        detail: L("Bookmark a file to find it here."),
                        actionTitle: L("Show all files"), artwork: "FavoritesEmpty"
                    ) { favorites = false }
                } else {
                    EmptyShelf(
                        "DeviceMark", title: L(folder == nil ? "No files on this device" : "This folder is empty"),
                        detail: L("Import files or download a saved cloud file."),
                        actionTitle: L("Import"), artwork: "DeviceEmpty"
                    ) { showImport() }
                }
            } else {
                if !favorites {
                    Button(action: showImport) {
                        HStack(spacing: 8) {
                            Glyph(name: "Document", size: 20)
                            Text(verbatim: L("Import"))
                        }
                    }.buttonStyle(BillowButton(primary: true)).padding(.vertical, 14)
                }
                if !items.isEmpty {
                    let title = L(favorites ? "Bookmarks" : "Files") + " · " + items.count.formatted(.number.locale(appLocale))
                    LibraryListing(title: title, actionTitle: L(favorites ? "Show all files" : "Bookmarks"),
                                   action: { favorites.toggle() }) { grid in
                        ForEach(items) { file in
                            LibraryItem(entry: file.entry, grid: grid, format: file.package ? "HLS" : nil,
                                        subtitle: file.localSubtitle,
                                        open: { desk.open(file.entry, queue: items.map(\.entry)) },
                                        removeBookmark: favorites ? { device.favorite(file) } : nil,
                                        options: { desk.deviceOptions(file) })
                        }
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: favorites)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                importItems(urls, name: { _, url in url.lastPathComponent }) { url in
                    try await FileImport.stage(url, forUpload: false)
                }
            } catch {
                if (error as NSError).code != NSUserCancelledError { desk.notice = error.userMessage }
            }
        }.photosPicker(
            isPresented: $photoPicker, selection: $photos, maxSelectionCount: 20,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: photos) { _, selection in
            guard !selection.isEmpty else { return }
            photos = []
            importItems(selection, name: { index, _ in
                String(format: L("Photo or video %@"), locale: appLocale, String(index + 1))
            }) { photo in
                guard let picked = try await photo.loadTransferable(type: PickedMedia.self) else {
                    throw Issue("This file could not be imported.")
                }
                return picked.url
            }
        }
    }
    private func importItems<Source>(_ selection: [Source], name: @escaping (Int, Source) -> String,
                                     load: @escaping (Source) async throws -> URL) {
        guard !selection.isEmpty else { return }
        desk.activity(message: L("Importing files…")) {
            var failures: [String] = []
            for (index, source) in selection.enumerated() {
                try desk.drive.api.check()
                do {
                    let copy = try await load(source)
                    defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
                    try device.importStagedCopy(copy, folder: folder)
                } catch {
                    try desk.drive.api.check()
                    failures.append(name(index, source) + " — " + error.userMessage)
                }
            }
            if !failures.isEmpty { desk.notice = failures.joined(separator: "\n") }
        }
    }
    private func showImport() {
        desk.note(
            L("Import"), "",
            [
                Choice(L("Import files"), glyph: "Document") {
                    desk.panel = nil
                    importing = true
                },
                Choice(L("Photos & videos"), glyph: "PhotoImport") {
                    desk.panel = nil
                    photoPicker = true
                }, desk.cancel,
            ])
    }
}

extension DeviceFile {
    var localSubtitle: String {
        let parts: [String?] = [favorite ? L("Bookmarked") : nil, origin != nil || package ? L("Offline") : nil, entry.displaySize]
        return parts.compactMap { $0 }.joined(separator: " · ")
    }
}

extension Desk {
    func downloadFile(_ entry: Entry) {
        activity(message: L("Preparing download…")) {
            var created = false
            let state = try await self.device.download(entry) { created = true }
            self.transferScope = state == .complete ? .completed : .queue
            self.transfers.removeAll()
            self.tab = .transfers
            if created { self.taskEnded(.downloadCreated) }
        }
    }

    func shareLocal(_ entry: Entry) {
        guard let file = device.book.files.first(where: { $0.id == entry.id }), !file.package else { return }
        activity {
            try self.device.requireAvailable(file)
            let source = self.device.url(file)
            let copy = try await Task.detached(priority: .userInitiated) {
                try ExportFile(source: source, name: entry.name)
            }.value
            try self.drive.api.check()
            self.shareCopy = copy
        }
    }

    func deviceOptions(_ file: DeviceFile) {
        let entry = file.entry
        var choices = [
            Choice(L(file.favorite ? "Remove bookmark" : "Bookmark"), glyph: "FavoriteMark") {
                self.panel = nil
                self.device.favorite(file)
            },
            Choice(L("Rename"), glyph: "Document") {
                self.panel = .name(L("Rename"), entry.name, lockExtension: true) { value in
                    self.panel = nil
                    self.activity { try self.device.updateFile(file) { $0.entry.name = value } }
                }
            },
            Choice(L("Move"), glyph: "Folder") {
                let destinations: [String?] = [nil] + (self.device.book.folders ?? []).map { Optional($0) }
                var moves = destinations.map { folder in
                    Choice(folder ?? L("On this device"), selected: folder == file.folder) {
                        self.panel = nil
                        self.activity { try self.device.updateFile(file) { $0.folder = folder } }
                    }
                }
                moves.append(Choice(L("New folder"), glyph: "Folder") {
                    self.panel = .name(L("New folder"), "") { name in
                        self.panel = nil
                        self.activity {
                            try self.device.makeFolder(name)
                            try self.device.updateFile(file) { $0.folder = name }
                        }
                    }
                })
                self.note(L("Move to"), entry.name, moves)
            }
        ]
        if !file.package {
            choices.append(Choice(L("Share or save to Files"), glyph: "ShareLink") {
                self.panel = nil
                self.shareLocal(entry)
            })
            if entry.canExportMedia {
                choices.append(Choice(L("Export media"), glyph: "Play") {
                    self.panel = nil
                    self.exportRequest = MediaExportRequest(item: entry)
                })
            }
            if entry.kind == .video {
                let title = L("Save video to Photos") + (drive.member == false ? " · " + L("Billow Plus") : "")
                choices.append(Choice(title, glyph: "PhotoImport") {
                    self.panel = nil
                    if self.drive.member == false { self.openPlans(); return }
                    self.activity {
                        try await self.device.saveVideoToPhotos(file)
                        self.notify(L("Saved to Photos."))
                    }
                })
            }
        }
        choices.append(Choice(L("Delete"), destructive: true, glyph: "CleanShelf") {
            self.note(L("Delete from this device?"), entry.name + "\n" + L("Cloud files are unchanged. This can’t be undone."), [
                Choice(L("Delete"), destructive: true) {
                    self.panel = nil
                    self.activity { try self.device.deleteLocal(file) }
                }, self.cancel
            ])
        })
        note(entry.name, file.localSubtitle, choices)
    }
}

struct FileShareSheet: UIViewControllerRepresentable {
    let file: ExportFile
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        // Saving videos to Photos has a dedicated action with a fresh entitlement check.
        if UTType(filenameExtension: file.url.pathExtension)?.conforms(to: .movie) == true {
            controller.excludedActivityTypes = [.saveToCameraRoll]
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension UploadJob {
    var transferStatus: String {
        if state == .queued || state == .uploading {
            if acknowledged == bytes { return L("Finalizing upload…") }
            if sent == bytes { return L("Waiting for confirmation…") }
        }
        switch state {
        case .queued: return L("Queued")
        case .uploading: return L("In progress")
        case .paused: return L("Paused")
        case .finalizing: return L("Finalizing upload…")
        case .syncing: return L(problem == nil ? "Syncing…" : "Uploaded")
        case .failed: return L("Failed")
        case .uncertain: return L("Needs review")
        case .complete: return L("Completed")
        }
    }
}

private struct TransferPlaceholder: View {
    enum State {
        case firstTransfer
        case idle
        case finished(uploads: Int, downloads: Int)
        case emptyHistory
        case awaitingResults

        var title: String {
            switch self {
            case .firstTransfer: L("No transfers yet")
            case .idle: L("Your queue is empty")
            case .finished: L("All transfers complete")
            case .emptyHistory, .awaitingResults: L("No completed transfers")
            }
        }

        var detail: String {
            switch self {
            case .firstTransfer: L("Upload files to your drive or download them for offline use.")
            case .idle, .finished: L("Open a download or find an upload in your drive.")
            case .emptyHistory: L("Finished uploads and downloads will appear here.")
            case .awaitingResults: L("Check the queue to see your progress.")
            }
        }
    }

    let state: State
    @EnvironmentObject private var desk: Desk
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.verticalSizeClass) private var verticalSize

    var body: some View {
        let compact = verticalSize == .compact || type.isAccessibilitySize
        ViewThatFits(in: .horizontal) {
            if verticalSize == .compact && !type.isAccessibilitySize {
                HStack(spacing: 24) {
                    artwork.frame(width: 156, height: 116)
                    message.frame(width: 304)
                }.fixedSize(horizontal: true, vertical: true)
            }
            VStack(spacing: compact ? 10 : 18) {
                artwork.frame(maxWidth: 156, maxHeight: compact ? 90 : 152)
                message
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, compact ? 0 : 24)
    }

    @ViewBuilder private var artwork: some View {
        switch state {
        case .firstTransfer, .idle:
            BillowIllustration("TransferQueue")
        case .finished:
            TransferSuccessArt()
        case .emptyHistory, .awaitingResults:
            BillowIllustration("TransferHistory")
        }
    }

    @ViewBuilder private func counts(_ uploads: Int, _ downloads: Int) -> some View {
        if uploads > 0 { Text(verbatim: L("Uploads") + " · " + uploads.formatted(.number.locale(appLocale))) }
        if downloads > 0 { Text(verbatim: L("Downloads") + " · " + downloads.formatted(.number.locale(appLocale))) }
    }

    private var message: some View {
        VStack(spacing: 0) {
            Text(verbatim: state.title).font(.title2.weight(.semibold)).tracking(-0.5)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if case .finished(let uploads, let downloads) = state {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 20) { counts(uploads, downloads) }.fixedSize()
                    VStack(spacing: 4) { counts(uploads, downloads) }
                }
                .font(.subheadline.weight(.medium)).monospacedDigit()
                .foregroundStyle(Color.secondaryInk).padding(.top, 8)
            } else {
                Text(verbatim: state.detail).font(.subheadline).foregroundStyle(Color.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 304).padding(.top, 8)
            }
            VStack(spacing: 10) {
                switch state {
                case .firstTransfer, .emptyHistory:
                    if Settings.value("uploadHost") != nil {
                        Button(L("Upload files")) { desk.push(.upload(0)) }
                        Button(L("Browse files")) { desk.push(.cloud(0, L("My drive"))) }
                            .buttonStyle(BillowButton())
                    } else {
                        Button(L("Browse files")) { desk.push(.cloud(0, L("My drive"))) }
                    }
                case .idle, .finished:
                    Button(L("View completed transfers")) { desk.transferScope = .completed }
                    if Settings.value("uploadHost") != nil {
                        Button(L("Upload files")) { desk.push(.upload(0)) }
                            .buttonStyle(BillowButton())
                    }
                case .awaitingResults:
                    Button(L("View queue")) { desk.transferScope = .queue }
                }
            }
            .buttonStyle(BillowButton(primary: true))
            .frame(maxWidth: 284).padding(.top, verticalSize == .compact ? 14 : 22)
        }
    }
}

// Selections and in-flight transfers share a type-only badge. Fetching a
// thumbnail here could request an original already being downloaded.
struct TransferFileLine<Control: View>: View {
    let item: Entry
    let detail: String?
    let format: String?
    let control: Control
    @Environment(\.dynamicTypeSize) private var type

    init(item: Entry, detail: String? = nil, format: String? = nil,
         @ViewBuilder control: () -> Control) {
        self.item = item
        self.detail = detail
        self.format = format
        self.control = control()
    }

    var body: some View {
        let stacked = VStack(alignment: .leading, spacing: 6) {
            file
            control
        }
        if type < .xxLarge {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    // Reserve room for the file name before measuring the localized action.
                    file.frame(minWidth: 164, idealWidth: 164, maxWidth: .infinity, alignment: .leading)
                    control.fixedSize()
                }
                stacked
            }
        } else {
            stacked
        }
    }

    private var file: some View {
        HStack(spacing: 12) {
            FileBadge(item: Entry(id: item.id, name: item.name, kind: item.kind), format: format)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.name).font(.body.weight(.medium))
                    .lineLimit(type.isAccessibilitySize ? nil : 3).truncationMode(.middle)
                if let detail {
                    Text(verbatim: detail).font(.footnote).monospacedDigit().foregroundStyle(Color.secondaryInk)
                        .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityElement(children: .combine)
    }
}

struct TransfersScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var device: DeviceLibrary
    @EnvironmentObject private var uploads: UploadQueue
    @EnvironmentObject private var drive: Drive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // History alone cannot distinguish a successful batch from removal of a failed task.
    @State private var batchIDs = Set<UUID>()
    @State private var successTick = false
    @State private var reviewOnly = false
    @Environment(\.scenePhase) private var phase
    private var scope: TransferScope { desk.transferScope }
    private var completed: [Transfer] { device.book.transfers.filter { $0.state == .complete } }
    private var queued: [Transfer] { device.book.transfers.filter { $0.state != .complete } }

    var body: some View {
        let pendingUploads = uploads.jobs.filter { $0.state != .complete }
        let finishedUploads = uploads.jobs.filter { $0.state == .complete }
        let pendingDownloads = queued
        let finishedDownloads = completed
        let pendingIDs = Set(pendingUploads.map(\.id) + pendingDownloads.map(\.id))
        let pendingCount = pendingUploads.count + pendingDownloads.count
        let reviewCount = pendingUploads.filter(\.needsReview).count + pendingDownloads.filter { $0.state == .failed }.count
        let finishedCount = finishedUploads.count + finishedDownloads.count
        let checkBatch = pendingCount == 0 && !batchIDs.isEmpty && device.error == nil && uploads.error == nil
        let uploadCount = checkBatch ? finishedUploads.lazy.filter { batchIDs.contains($0.id) }.count : 0
        let downloadCount = checkBatch ? finishedDownloads.lazy.filter { batchIDs.contains($0.id) }.count : 0
        let batchComplete = checkBatch && uploadCount + downloadCount == batchIDs.count
        Column(spacing: 16, header: VStack(spacing: 10) {
            ShelfHeader {
                Text(verbatim: L("Transfers")).font(.title2.weight(.semibold)).tracking(-0.5)
                    .accessibilityAddTraits(.isHeader)
            }
            ViewSwitcher(values: TransferScope.allCases, selection: $desk.transferScope) { scope in
                let reviewing = scope == .queue && reviewOnly
                let count = reviewing ? reviewCount : (scope == .queue ? pendingCount : finishedCount)
                let name = L(reviewing ? "Needs review" : (scope == .queue ? "Queue" : "Completed"))
                return count == 0 ? name : name + " · " + count.formatted(.number.locale(appLocale))
            }
        }) {
            if let issue = uploads.error {
                Problem(message: L("Uploads") + " · " + issue) { uploads.foreground() }
            }
            if let issue = device.error {
                Problem(message: L("Downloads") + " · " + issue) {
                    desk.activity(message: L("Loading files…")) { await device.reconnect() }
                }
            }
            if scope == .queue {
                if pendingCount == 0 {
                    if device.error == nil && uploads.error == nil {
                        if batchComplete {
                            TransferPlaceholder(state: .finished(uploads: uploadCount, downloads: downloadCount))
                        } else {
                            TransferPlaceholder(state: finishedCount > 0 ? .idle : .firstTransfer)
                        }
                    }
                } else {
                    queue(uploads: pendingUploads, downloads: pendingDownloads)
                }
            } else if finishedCount == 0 {
                if device.error == nil && uploads.error == nil {
                    TransferPlaceholder(state: pendingCount > 0 ? .awaitingResults : .emptyHistory)
                }
            } else {
                if !finishedUploads.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        SectionLine(title: groupTitle("Uploads", finishedUploads.count), action: L("Clear records")) {
                            confirmClear("Uploads", ids: Set(finishedUploads.map(\.id)), clear: uploads.clearCompleted)
                        }
                        ForEach(finishedUploads) { job in uploadRow(job) }
                    }
                }
                if !finishedDownloads.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        SectionLine(title: groupTitle("Downloads", finishedDownloads.count), action: L("Clear records")) {
                            confirmClear("Downloads", ids: Set(finishedDownloads.map(\.id)), clear: device.clearCompleted)
                        }
                        ForEach(finishedDownloads) { row in transferRow(row) }
                    }
                }
            }
        }
        .onChange(of: scope) { _, _ in reviewOnly = false }
        .onChange(of: desk.tab) { _, _ in reviewOnly = false }
        .onChange(of: pendingIDs, initial: true) { previous, current in
            if current.isEmpty {
                reviewOnly = false
                guard !previous.isEmpty, batchComplete, phase == .active, desk.tab == .transfers,
                      scope == .queue, desk.currentPage == nil, desk.panel == nil, desk.media == nil else { return }
                successTick.toggle()
                UIAccessibility.post(notification: .announcement, argument: L("All transfers complete"))
                return
            }
            if !current.isSubset(of: previous) { reviewOnly = false }
            if previous.isEmpty { batchIDs = current }
            else if !current.isSubset(of: batchIDs) { batchIDs.formUnion(current) }
        }
        .sensoryFeedback(.success, trigger: successTick)
    }

    private func groupTitle(_ key: String, _ count: Int) -> String {
        L(key) + " · " + count.formatted(.number.locale(appLocale))
    }

    private func queue(uploads: [UploadJob], downloads: [Transfer]) -> some View {
        // Preserve queue order. Only narrow it on request, and return to the full
        // queue as soon as there is nothing left for the user to resolve.
        let flaggedUploads = uploads.filter(\.needsReview)
        let flaggedDownloads = downloads.filter { $0.state == .failed }
        let flaggedCount = flaggedUploads.count + flaggedDownloads.count
        let filtering = reviewOnly && flaggedCount > 0
        let retryable = Set(flaggedUploads.filter { $0.canRetryInBatch(plus: drive.member == true, quota: drive.quota) }.map(\.id))
        let retryCount = retryable.count + flaggedDownloads.count
        let visibleUploads = filtering ? flaggedUploads : uploads
        let visibleDownloads = filtering ? flaggedDownloads : downloads
        return VStack(alignment: .leading, spacing: 16) {
            if flaggedCount > 0 && (filtering || flaggedCount < uploads.count + downloads.count) {
                Button { reviewOnly.toggle() } label: {
                    HStack(spacing: 10) {
                        Glyph(name: "List", size: 16).foregroundStyle(Color.ember)
                        Text(verbatim: filtering ? L("View queue") : groupTitle("Needs review", flaggedCount))
                            .font(.subheadline.weight(.semibold)).foregroundStyle(filtering ? Color.brand : Color.ember)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 44)
                    .controlGlass(in: RoundedRectangle(cornerRadius: 15), interactive: true, tint: Color.ember.opacity(0.06))
                    .contentShape(Rectangle())
                }
                .buttonStyle(BillowPress())
                .accessibilityAddTraits(filtering ? .isSelected : [])
                .accessibilityHint(Text(verbatim: filtering ? L("View queue") : L("Needs review")))
            }
            if retryCount > 1 || device.retryingFailures {
                Button(device.retryingFailures ? L("Preparing download…") : groupTitle("Retry all", retryCount)) {
                    guard !device.retryingFailures, !desk.busy else { return }
                    self.uploads.retryFailed(retryable)
                    device.retryFailed(flaggedDownloads)
                }
                .buttonStyle(BillowButton(isLoading: device.retryingFailures))
                .disabled(device.retryingFailures || desk.busy)
                .accessibilityIdentifier("transfers.retryAll")
            }
            if drive.member == false && !visibleDownloads.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L("Free downloads: 300 KB/s")).font(.subheadline.weight(.medium))
                    TextAction(L("Faster transfers with Plus")) { desk.openPlans() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
                .billowFrost(radius: 18)
            }
            if !visibleUploads.isEmpty {
                LazyVStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: groupTitle("Uploads", visibleUploads.count),
                                action: Settings.value("uploadHost") == nil || filtering ? nil : L("Upload files")) {
                        desk.push(.upload(0))
                    }
                    ForEach(visibleUploads) { job in uploadRow(job) }
                }
            }
            if !visibleDownloads.isEmpty {
                LazyVStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: groupTitle("Downloads", visibleDownloads.count))
                    ForEach(visibleDownloads) { row in transferRow(row) }
                }
            }
        }
        .onChange(of: flaggedCount, initial: true) { _, count in
            if count == 0 { reviewOnly = false }
        }
    }

    private func confirmClear(_ group: String, ids: Set<UUID>, clear: @escaping (Set<UUID>) -> Void) {
        // Keep any files that finish while the confirmation is on screen in history.
        desk.note(L(group == "Uploads" ? "Clear upload records?" : "Clear download records?"), groupTitle(group, ids.count) + "\n" + L("Only these records will be cleared. Your files will be kept."), [
            Choice(L("Clear records"), destructive: true) {
                desk.panel = nil
                clear(ids)
            },
            desk.cancel,
        ])
    }

    private func transferControl(_ title: String, file: String, primary: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title).frame(minWidth: 52)
        }
        .buttonStyle(BillowButton(primary: primary, compact: true))
        .accessibilityLabel(Text(verbatim: title + ", " + file))
    }

    @ViewBuilder private func transferProgress(_ status: String, amount: String?, fraction: Double?, tint: Color) -> some View {
        let progress: Double? = fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        VStack(alignment: .leading, spacing: 8) {
            let summary = Text(verbatim: status).foregroundStyle(tint).fontWeight(.semibold)
            let percent = Group {
                if let progress, progress < 1 {
                    Text(min(0.99, progress), format: .percent.precision(.fractionLength(0)).locale(appLocale))
                        .fontWeight(.semibold).foregroundStyle(tint)
                }
            }
            let bytes = amount.map { Text(verbatim: $0).foregroundStyle(Color.secondaryInk) }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    summary.fixedSize()
                    Spacer(minLength: 0)
                    if let bytes { bytes.fixedSize() }
                    percent.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        summary
                        Spacer(minLength: 0)
                        percent.layoutPriority(1)
                    }
                    if let bytes { bytes }
                }
            }.font(.subheadline).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            if let progress {
                Meter(fraction: progress, tint: tint)
                    .animation(reduceMotion ? nil : .linear(duration: 0.14), value: progress)
            }
        }.accessibilityElement(children: .combine)
    }

    private func uploadRow(_ job: UploadJob) -> some View {
        let current = job.receipt.flatMap { drive.inventory?.nodes[$0.node] }
        let entry = current ?? Entry(id: job.id.uuidString, name: job.name, kind: .resolve(job.name), size: job.bytes)
        let parent = current?.parent ?? job.parent
        let folder = parent == 0 ? L("My drive") : drive.inventory?.nodes[parent]?.name ?? L("Destination")
        let issue = uploadProblem(job)
        let canPause = job.state == .queued || job.state == .uploading
        let showMeter = job.state == .uploading || job.state == .finalizing
            || (job.sent > 0 && [.paused, .queued, .failed].contains(job.state))
        let amount = showMeter && job.sent < job.bytes
            ? formatBytes(job.sent) + " / " + formatBytes(job.bytes) : formatBytes(job.bytes)
        let active = (canPause && showMeter) || job.state == .finalizing
        let tint: Color = issue != nil ? .ember : (active ? .brand : .secondaryInk)
        return VStack(alignment: .leading, spacing: 10) {
            if job.state == .complete {
                EntryRow(item: Entry(id: entry.id, name: entry.name, kind: entry.kind, size: job.bytes),
                         subtitle: [folder, formatBytes(job.bytes), job.receipt?.date.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · "),
                         open: { openDestination(job) }, trailing: { confirmClear("Uploads", ids: [job.id], clear: uploads.clearCompleted) },
                         optionsLabel: L("Remove record"), showsDisclosure: true)
                    .accessibilityHint(Text(verbatim: L("Show in folder")))
                    .onRemoveRecordSwipe { confirmClear("Uploads", ids: [job.id], clear: uploads.clearCompleted) }
            } else {
                TransferFileLine(item: entry, detail: folder) {
                    if drive.member == false && job.needsUpgrade(plus: false, quota: drive.quota) {
                        transferControl(L("Upgrade to Plus"), file: entry.name, primary: true) { desk.openPlans() }
                    } else if canPause {
                        transferControl(L("Pause"), file: entry.name) { uploads.pause(job.id) }
                    } else if job.state == .paused || job.state == .failed || job.canRestart {
                        transferControl(L(job.state == .paused ? "Resume" : "Retry"), file: entry.name, primary: true) {
                            uploads.retry(job.id)
                        }
                    } else if job.state == .syncing && issue != nil {
                        transferControl(L("Retry sync"), file: entry.name, primary: true) { uploads.retry(job.id) }
                    }
                }.padding(.top, 16)
                transferProgress(job.transferStatus, amount: amount, fraction: showMeter ? job.progress : nil, tint: tint)
                if let issue {
                    Text(verbatim: issue).font(.subheadline).foregroundStyle(Color.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if job.state == .queued || job.state == .paused || job.state == .failed || job.state == .uncertain || job.state == .syncing {
                    transferActions {
                        if (job.state == .uncertain && !job.canRestart) || job.state == .syncing {
                            Button(L("Show in folder")) { openDestination(job) }.buttonStyle(BillowButton(compact: true))
                        }
                        if job.state != .syncing || issue != nil {
                            let title = L(job.state == .uncertain || job.state == .syncing ? "Remove record" : "Remove from queue")
                            TextAction(title, color: .ember) { confirmRemoval(job) }
                                .accessibilityLabel(Text(verbatim: title + ", " + entry.name))
                        }
                    }
                }
                Hairline().padding(.top, 6)
            }
        }
    }

    private func uploadProblem(_ job: UploadJob) -> String? {
        if job.restricted, drive.member == false,
           let warning = TransferLimits(plus: false, quota: drive.quota).uploadWarning(for: job.bytes) {
            return warning
        }
        if let message = job.problem, !message.isEmpty { return message }
        if job.state == .uncertain { return UploadFailure.confirmationUncertain.localizedDescription }
        if job.state == .failed { return L("Upload failed. Try again.") }
        return nil
    }

    private func confirmRemoval(_ job: UploadJob) {
        confirmRemoval(name: job.name, recordOnly: job.state == .uncertain || job.state == .syncing) {
            guard let current = uploads.jobs.first(where: { $0.id == job.id }), current.state == job.state,
                  current.state != .syncing || current.problem != nil else { return }
            if current.state == .queued { uploads.pause(job.id) }
            uploads.remove(job.id)
        }
    }

    private func confirmRemoval(name: String, recordOnly: Bool, remove: @escaping () -> Void) {
        let detail = L(recordOnly ? "Removing this record won’t delete any file from your drive." : "The original file will be kept.")
        desk.note(L(recordOnly ? "Remove record?" : "Remove from queue?"), name + "\n" + detail, [
            Choice(L(recordOnly ? "Remove record" : "Remove from queue"), destructive: true) {
                desk.panel = nil
                remove()
            },
            desk.cancel,
        ])
    }

    private func transferActions<Content: View>(@ViewBuilder _ actions: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { actions() }.fixedSize(horizontal: true, vertical: true)
            VStack(alignment: .leading, spacing: 0) { actions() }
        }
    }

    private func openDestination(_ job: UploadJob) {
        if job.parent == 0 && job.state != .complete {
            desk.push(.cloud(0, L("My drive")))
            return
        }
        desk.activity {
            let snapshot = try await drive.accountSnapshot()
            // A completed file can move after the upload. For unconfirmed writes the intended folder is still useful.
            let current = job.receipt.flatMap { snapshot.inventory.nodes[$0.node] }
            if job.state == .complete, job.receipt != nil, current == nil {
                throw Issue("This saved file is no longer available.")
            }
            let parent = current?.parent ?? job.parent
            guard let capacity = drive.capacity else { throw Issue("Your storage usage could not be confirmed.") }
            try snapshot.inventory.destination(parent, limit: capacity)
            desk.push(.cloud(parent, snapshot.inventory.nodes[parent]?.name ?? L("My drive")))
        }
    }

    @ViewBuilder private func transferRow(_ row: Transfer) -> some View {
        if row.state == .complete {
            let file = device.book.files.first { $0.id == row.localID }
            EntryRow(
                item: file?.entry ?? row.source, format: row.packagePath != nil ? "HLS" : nil,
                subtitle: [L("Offline"), file?.folder ?? L("On this device"), file?.entry.created?.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · "),
                open: {
                    guard let file else {
                        desk.notice = L("Offline file is unavailable. Download it again.")
                        return
                    }
                    let files = Dictionary(device.book.files.map { ($0.id, $0.entry) }, uniquingKeysWith: { a, _ in a })
                    let queue = completed.compactMap { event in event.localID.flatMap { files[$0] } }
                    desk.open(file.entry, queue: queue)
                }, trailing: { confirmClear("Downloads", ids: [row.id], clear: device.clearCompleted) },
                optionsLabel: L("Remove record"), showsDisclosure: true)
                .accessibilityHint(Text(verbatim: L("Open offline file")))
                .onRemoveRecordSwipe { confirmClear("Downloads", ids: [row.id], clear: device.clearCompleted) }
        } else {
            let name = row.source.name
            let status = row.state == .active ? "In progress" : (row.state == .paused ? "Paused" : "Failed")
            let tint: Color = row.state == .active ? .brand : (row.state == .paused ? .secondaryInk : .ember)
            let total = row.expected.flatMap { $0 > 0 ? $0 : nil }
            let amount = formatBytes(row.received) + (total.map { " / " + formatBytes($0) } ?? "")
            let progress = row.fraction ?? total.map { Double(row.received) / Double($0) }
            VStack(alignment: .leading, spacing: 10) {
                TransferFileLine(item: row.source, format: row.fraction != nil || row.packagePath != nil ? "HLS" : nil) {
                    if row.state == .active {
                        transferControl(L("Pause"), file: name) { device.pause(row.id) }
                    } else {
                        transferControl(L(row.state == .paused ? "Resume" : "Retry"), file: name, primary: true) {
                            desk.activity(message: L("Preparing download…")) {
                                // Retrying one file must not hide other paused or failed tasks.
                                _ = try await device.download(row.source, retry: row.id)
                            }
                        }.disabled(desk.busy)
                    }
                }.padding(.top, 16)
                transferProgress(L(status), amount: row.fraction == nil ? amount : nil, fraction: progress, tint: tint)
                if row.state == .failed {
                    let issue = row.problem?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    Text(verbatim: issue.isEmpty ? L("Download interrupted. Retry to continue.") : issue).font(.subheadline)
                        .foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
                }
                if row.state == .paused || row.state == .failed {
                    TextAction(L("Remove from queue"), color: .ember) {
                        confirmRemoval(name: name, recordOnly: false) {
                            guard let current = device.book.transfers.first(where: { $0.id == row.id }),
                                  current.attempt == row.attempt, current.state == row.state else { return }
                            device.remove(row.id)
                        }
                    }.accessibilityLabel(Text(verbatim: L("Remove from queue") + ", " + name))
                }
                Hairline().padding(.top, 6)
            }
        }
    }
}
