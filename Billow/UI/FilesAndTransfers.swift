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
            problem = error.localizedDescription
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
        Column {
            PageHead(title: title)
            CloudDirectory(parent: parent, listing: listing, visible: true)
        }.refreshable { await listing.load(parent, drive: drive, pull: true) }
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
        VStack(alignment: .leading, spacing: 0) {
            if parent == 0 {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: L("Available")).font(.subheadline).foregroundStyle(Color.secondaryInk)
                    Text(verbatim: drive.availableSpaceLabel)
                        .font(.title2.weight(.semibold)).monospacedDigit().tracking(-0.5)
                    if let available = drive.remaining, let capacity = drive.capacity, capacity > 0 {
                        Meter(fraction: Double(available) / Double(capacity))
                    }
                }.padding(.bottom, 20).frame(maxWidth: .infinity, alignment: .leading)
            }
            if Settings.value("uploadHost") == nil {
                Text(verbatim: L("Cloud upload is currently unavailable."))
                    .font(.subheadline).foregroundStyle(Color.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
            } else {
                Button { desk.push(.upload(parent)) } label: {
                    HStack(spacing: 10) {
                        Glyph(name: "UploadMark", size: 21)
                        Text(verbatim: L("Upload files"))
                    }
                }.buttonStyle(BillowButton(primary: true)).padding(.bottom, 12)
            }
            if listing.problem == nil && listing.rows?.isEmpty == true {
                EmptyShelf(
                    parent == 0 ? "BillowDrive" : "FileStack",
                    title: L(parent == 0 ? "Your drive is empty" : "This folder is empty"),
                    detail: L("Create a folder or save files from a share."),
                    actionTitle: L("New folder"), action: createFolder)
            } else {
                if rows.count > 1 {
                    let sort = TextAction(L("Sort by") + " · " + order.title) {
                        desk.note(L("Sort by"), "", DirectoryOrder.allCases.map { option in
                            Choice(option.title, primary: option == order) {
                                order = option
                                desk.panel = nil
                            }
                        } + [desk.cancel])
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            sort.fixedSize()
                            Spacer(minLength: 0)
                            TextAction(L("New folder"), createFolder).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            sort
                            TextAction(L("New folder"), createFolder)
                        }
                    }
                } else {
                    SectionLine(title: L("Cloud files"), action: L("New folder"), run: createFolder)
                }
                if let issue = listing.problem { Problem(message: issue) { retry += 1 } }
                if listing.loading == .automatic && visible && listing.rows == nil {
                    ProgressMessage(line: L("Loading files…"))
                }
            }
            LazyVStack(spacing: 0) {
                ForEach(order.arrange(rows)) { row in
                    EntryRow(
                        item: row, subtitle: drive.isLocked(row) ? L("Locked") + " · " + row.displaySize : row.displaySize,
                        open: { open(row) }, trailing: { desk.folderOptions(row) })
                }
            }
        }.task(id: "\(parent):\(drive.revision):\(retry):\(visible)") {
            guard visible else { return }
            await listing.load(parent, drive: drive)
        }
    }
    private func createFolder() {
        desk.panel = .name(L("New folder"), "") { name in
            desk.panel = nil
            desk.activity { try await drive.change(.create(name, parent)) }
        }
    }
    private func open(_ row: Entry) {
        if row.kind == .folder, let id = row.node {
            if drive.isLocked(row) {
                desk.notice = L("This file is locked.")
                return
            }
            desk.push(.cloud(id, row.name))
        } else {
            desk.open(row, queue: order.arrange(rows).filter { $0.kind != .folder && !drive.isLocked($0) })
        }
    }
}

private final class ExportFile: Identifiable, Sendable {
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
private struct Exporter: UIViewControllerRepresentable {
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
        Column {
            PageHead(title: L("On this device"))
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
    @State private var export: ExportFile?
    var items: [DeviceFile] { device.book.files.filter { !favorites || $0.favorite } }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !items.isEmpty || device.error != nil {
                SectionLine(title: L(favorites ? "Favorites" : "On this device"), action: L("Import"), run: showImport)
                TextAction(L(favorites ? "Show all files" : "Favorites")) { favorites.toggle() }
            }
            if let issue = device.error { Text(verbatim: issue).font(.callout).foregroundStyle(Color.ember) }
            if items.isEmpty && device.error == nil {
                if favorites {
                    EmptyShelf(
                        "FavoriteMark", title: L("No favorites yet"),
                        detail: L("Mark a file as a favorite to find it here."),
                        actionTitle: L("Show all files")
                    ) { favorites = false }
                } else {
                    EmptyShelf(
                        "DeviceMark", title: L("No files on this device"),
                        detail: L("Import files or download a saved cloud file."),
                        actionTitle: L("Import"), action: showImport)
                }
            }
            LazyVStack(spacing: 0) {
                ForEach(items) { file in
                    EntryRow(
                        item: file.entry, format: file.package ? "HLS" : nil,
                        open: { desk.open(file.entry, queue: items.map(\.entry)) },
                        trailing: { options(file) })
                }
            }
        }.fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                importItems(urls, name: { _, url in url.lastPathComponent }) { url in
                    try await FileImport.stage(url, forUpload: false)
                }
            } catch {
                if (error as NSError).code != NSUserCancelledError { desk.notice = error.localizedDescription }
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
        }.sheet(item: $export) { item in
            Exporter(file: item) { export = nil }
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
                    try device.importStagedCopy(copy)
                } catch {
                    try desk.drive.api.check()
                    failures.append(name(index, source) + " — " + error.localizedDescription)
                }
            }
            if !failures.isEmpty { desk.notice = failures.joined(separator: "\n") }
        }
    }
    private func showImport() {
        desk.note(
            L("Import"), "",
            [
                Choice(L("Import files"), primary: true) {
                    desk.panel = nil
                    importing = true
                },
                Choice(L("Import photos")) {
                    desk.panel = nil
                    photoPicker = true
                }, desk.cancel,
            ])
    }
    func options(_ file: DeviceFile) {
        var choices = [
            Choice(L(file.favorite ? "Remove favorite" : "Add favorite")) {
                device.favorite(file)
                desk.panel = nil
            }
        ]
        if !file.package {
            choices.append(
                Choice(L("Export to Files")) {
                    desk.panel = nil
                    desk.activity {
                        try device.requireAvailable(file)
                        let source = device.url(file)
                        let name = file.entry.name
                        let copy = try await Task.detached(priority: .userInitiated) {
                            try ExportFile(source: source, name: name)
                        }.value
                        try desk.drive.api.check()
                        export = copy
                    }
                })
            if file.entry.kind == .video {
                let needsPlus = desk.drive.member == false
                let title = L("Save video to Photos") + (needsPlus ? " · " + L("Billow Plus") : "")
                choices.append(
                    Choice(title) {
                        desk.panel = nil
                        if needsPlus && desk.drive.member == false {
                            desk.openPlans()
                            return
                        }
                        desk.activity {
                            try await device.saveVideoToPhotos(file)
                            desk.notice = L("Saved to Photos.")
                        }
                    })
            }
        }
        choices.append(desk.cancel)
        desk.note(file.entry.name, file.entry.displaySize, choices)
    }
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
                    artwork.frame(width: 162, height: 116)
                    message.frame(width: 304)
                }.fixedSize(horizontal: true, vertical: true)
            }
            VStack(spacing: compact ? 10 : 18) {
                artwork.frame(maxWidth: 228, maxHeight: compact ? 90 : 152)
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
            Image(decorative: "TransferQueue").resizable().scaledToFit()
        case .finished:
            TransferSuccessArt()
        case .emptyHistory, .awaitingResults:
            Image(decorative: "TransferHistory").resizable().scaledToFit()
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
            VStack(spacing: 4) {
                switch state {
                case .firstTransfer, .emptyHistory:
                    Button(L("Upload files")) { desk.push(.upload(0)) }
                    TextAction(L("Browse files")) { desk.push(.cloud(0, L("My drive"))) }
                case .idle, .finished:
                    Button(L("View completed transfers")) { desk.transferScope = .completed }
                    TextAction(L("Upload files")) { desk.push(.upload(0)) }
                case .awaitingResults:
                    Button(L("View queue")) { desk.transferScope = .queue }
                }
            }
            .buttonStyle(BillowButton(primary: true))
            .frame(maxWidth: 284).padding(.top, verticalSize == .compact ? 14 : 22)
        }
    }
}

struct TransfersScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var device: DeviceLibrary
    @EnvironmentObject private var uploads: UploadQueue
    @EnvironmentObject private var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // History alone cannot distinguish a successful batch from removal of a failed task.
    @State private var batchIDs = Set<UUID>()
    @State private var successTick = false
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
        let finishedCount = finishedUploads.count + finishedDownloads.count
        let checkBatch = pendingCount == 0 && !batchIDs.isEmpty && device.error == nil && uploads.error == nil
        let uploadCount = checkBatch ? finishedUploads.lazy.filter { batchIDs.contains($0.id) }.count : 0
        let downloadCount = checkBatch ? finishedDownloads.lazy.filter { batchIDs.contains($0.id) }.count : 0
        let batchComplete = checkBatch && uploadCount + downloadCount == batchIDs.count
        Column(spacing: 16) {
            ShelfHeader {
                Text(verbatim: L("Transfers")).font(.title2.weight(.semibold)).tracking(-0.5)
                    .accessibilityAddTraits(.isHeader)
            }
            ViewSwitcher(values: TransferScope.allCases, selection: $desk.transferScope) { scope in
                let count = scope == .queue ? pendingCount : finishedCount
                let name = L(scope == .queue ? "Queue" : "Completed")
                return count == 0 ? name : name + " · " + String(count)
            }
            if let issue = uploads.error {
                transferError(L("Uploads"), issue)
                TextAction(L("Retry")) { uploads.foreground() }
            }
            if let issue = device.error {
                transferError(L("Downloads"), issue)
                TextAction(L("Retry")) { desk.activity { await device.reconnect() } }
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
                    if !pendingUploads.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            SectionLine(title: L("Uploads"), action: L("Upload files")) { desk.push(.upload(0)) }
                            ForEach(pendingUploads) { job in uploadRow(job) }
                        }
                    }
                    if !pendingDownloads.isEmpty {
                        // Keep a task in place when its state changes under the user's finger.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            SectionLine(title: L("Downloads"))
                            ForEach(pendingDownloads) { row in transferRow(row) }
                        }
                    }
                }
            } else if finishedCount == 0 {
                if device.error == nil && uploads.error == nil {
                    TransferPlaceholder(state: pendingCount > 0 ? .awaitingResults : .emptyHistory)
                }
            } else {
                if !finishedUploads.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        SectionLine(title: L("Uploads"), action: L("Clear records")) {
                            confirmClear("Uploads", ids: Set(finishedUploads.map(\.id)), clear: uploads.clearCompleted)
                        }
                        ForEach(finishedUploads) { job in uploadRow(job) }
                    }
                }
                if !finishedDownloads.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        SectionLine(title: L("Downloads"), action: L("Clear records")) {
                            confirmClear("Downloads", ids: Set(finishedDownloads.map(\.id)), clear: device.clearCompleted)
                        }
                        ForEach(finishedDownloads) { row in transferRow(row) }
                    }
                }
            }
        }
        .onChange(of: pendingIDs, initial: true) { previous, current in
            if current.isEmpty {
                guard !previous.isEmpty, batchComplete, phase == .active, desk.tab == .transfers,
                      scope == .queue, desk.currentPage == nil, desk.panel == nil, desk.media == nil else { return }
                successTick.toggle()
                UIAccessibility.post(notification: .announcement, argument: L("All transfers complete"))
                return
            }
            if previous.isEmpty { batchIDs = current }
            else if !current.isSubset(of: batchIDs) { batchIDs.formUnion(current) }
        }
        .sensoryFeedback(.success, trigger: successTick)
    }

    private func transferError(_ title: String, _ issue: String) -> some View {
        Text(verbatim: title + " · " + issue).font(.subheadline).foregroundStyle(Color.ember)
    }

    private func confirmClear(_ group: String, ids: Set<UUID>, clear: @escaping (Set<UUID>) -> Void) {
        // Keep any files that finish while the confirmation is on screen in history.
        desk.note(L(group) + " · " + String(ids.count), L("Only these records will be cleared. Your files will be kept."), [
            Choice(L("Clear records"), destructive: true) {
                desk.panel = nil
                clear(ids)
            },
            desk.cancel,
        ])
    }

    private func transferHeading<Control: View>(_ item: Entry, detail: String? = nil, format: String? = nil,
                                                @ViewBuilder control: () -> Control) -> some View {
        let layout = type >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return layout {
            HStack(spacing: 12) {
                // FileBadge may fetch an image's original for a thumbnail. Pending rows
                // only need the type. The transfer owns the single remote request.
                FileBadge(item: Entry(id: item.id, name: item.name, kind: item.kind), format: format)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.name).font(.body.weight(.semibold))
                        .lineLimit(type.isAccessibilitySize ? nil : 3).truncationMode(.middle)
                    if let detail {
                        Text(verbatim: detail).font(.footnote).foregroundStyle(Color.secondaryInk)
                            .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.accessibilityElement(children: .combine)
            control()
        }
    }

    private func transferControl(_ title: String, file: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.vertical, 8).frame(minWidth: 72, minHeight: 44)
                .foregroundStyle(Color.brand).background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 13))
                .contentShape(Rectangle())
        }.buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: title + ", " + file))
    }

    @ViewBuilder private func transferProgress(_ status: String, amount: String?, fraction: Double?, tint: Color) -> some View {
        let progress: Double? = fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        VStack(alignment: .leading, spacing: 7) {
            if let progress {
                Meter(fraction: progress, tint: tint)
                    .animation(reduceMotion ? nil : .linear(duration: 0.14), value: progress)
            }
            let summary = Text(verbatim: status).foregroundStyle(tint).fontWeight(.semibold)
            let values = Group {
                if let amount { Text(verbatim: amount).foregroundStyle(Color.secondaryInk) }
                if let progress, progress < 1 {
                    Text(min(0.99, progress), format: .percent.precision(.fractionLength(0)))
                        .fontWeight(.semibold).foregroundStyle(tint)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    summary
                    Spacer(minLength: 0)
                    values
                }.fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) { summary; values }
            }.font(.footnote).monospacedDigit()
        }.accessibilityElement(children: .combine)
    }

    private func uploadRow(_ job: UploadJob) -> some View {
        let current = job.receipt.flatMap { drive.inventory?.nodes[$0.node] }
        let entry = current ?? Entry(id: job.id.uuidString, name: job.name, kind: .resolve(job.name), size: job.bytes)
        let parent = current?.parent ?? job.parent
        let folder = parent == 0 ? L("My drive") : drive.inventory?.nodes[parent]?.name ?? "#\(parent)"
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
                         subtitle: folder + " · " + formatBytes(job.bytes), open: { openDestination(job) }, showsDisclosure: true)
                    .accessibilityHint(Text(verbatim: L("Show in folder")))
            } else {
                transferHeading(entry, detail: folder) {
                    if canPause {
                        transferControl(L("Pause"), file: entry.name) { uploads.pause(job.id) }
                    } else if job.state == .paused || job.state == .failed || job.canRestart {
                        transferControl(L(job.state == .paused ? "Resume" : "Retry"), file: entry.name) {
                            uploads.retry(job.id)
                        }
                    } else if job.state == .syncing && issue != nil {
                        transferControl(L("Retry sync"), file: entry.name) { uploads.retry(job.id) }
                    }
                }.padding(.top, 12)
                transferProgress(job.transferStatus, amount: amount, fraction: showMeter ? job.progress : nil, tint: tint)
                if let issue {
                    Text(verbatim: issue).font(.footnote).foregroundStyle(Color.ember)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if job.state == .paused || job.state == .failed || job.state == .uncertain || job.state == .syncing {
                    transferActions {
                        if job.restricted && drive.member == false {
                            TextAction(L("See Plus plans")) { desk.openPlans() }
                        }
                        if (job.state == .uncertain && !job.canRestart) || job.state == .syncing {
                            TextAction(L("Show in folder")) { openDestination(job) }
                        }
                        if job.state != .syncing || issue != nil {
                            let title = L(job.state == .uncertain || job.state == .syncing ? "Remove record" : "Remove from queue")
                            TextAction(title, color: .ember) { confirmRemoval(job) }
                                .accessibilityLabel(Text(verbatim: title + ", " + entry.name))
                        }
                    }
                }
                Hairline().padding(.top, 3)
            }
        }
    }

    private func uploadProblem(_ job: UploadJob) -> String? {
        if let message = job.problem, !message.isEmpty { return message }
        if job.state == .uncertain { return UploadFailure.confirmationUncertain.localizedDescription }
        if job.state == .failed { return L("Upload failed. Try again.") }
        return nil
    }

    private func confirmRemoval(_ job: UploadJob) {
        confirmRemoval(name: job.name, recordOnly: job.state == .uncertain || job.state == .syncing) {
            guard let current = uploads.jobs.first(where: { $0.id == job.id }), current.state == job.state,
                  current.state != .syncing || current.problem != nil else { return }
            uploads.remove(job.id)
        }
    }

    private func confirmRemoval(name: String, recordOnly: Bool, remove: @escaping () -> Void) {
        let detail = L(recordOnly ? "Removing this record won’t delete any file from your drive." : "The original file will be kept.")
        desk.note(name, detail, [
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
                open: {
                    guard let file else {
                        desk.notice = L("Offline file is unavailable. Download it again.")
                        return
                    }
                    let files = Dictionary(device.book.files.map { ($0.id, $0.entry) }, uniquingKeysWith: { a, _ in a })
                    let queue = completed.compactMap { event in event.localID.flatMap { files[$0] } }
                    desk.open(file.entry, queue: queue)
                }, showsDisclosure: true)
                .accessibilityHint(Text(verbatim: L("Open offline file")))
        } else {
            let name = row.source.name
            let status = row.state == .active ? "In progress" : (row.state == .paused ? "Paused" : "Failed")
            let tint: Color = row.state == .active ? .brand : (row.state == .paused ? .secondaryInk : .ember)
            let total = row.expected.flatMap { $0 > 0 ? $0 : nil }
            let amount = formatBytes(row.received) + (total.map { " / " + formatBytes($0) } ?? "")
            let progress = row.fraction ?? total.map { Double(row.received) / Double($0) }
            VStack(alignment: .leading, spacing: 10) {
                transferHeading(row.source, format: row.fraction != nil || row.packagePath != nil ? "HLS" : nil) {
                    if row.state == .active {
                        transferControl(L("Pause"), file: name) { device.pause(row.id) }
                    } else {
                        transferControl(L(row.state == .paused ? "Resume" : "Retry"), file: name) {
                            desk.activity(message: L("Preparing download…")) {
                                // Retrying one file must not hide other paused or failed tasks.
                                _ = try await device.download(row.source, retry: row.id)
                            }
                        }.disabled(desk.busy)
                    }
                }.padding(.top, 12)
                transferProgress(L(status), amount: row.fraction == nil ? amount : nil, fraction: progress, tint: tint)
                if row.state == .failed {
                    Text(verbatim: row.problem ?? L("Download interrupted. Retry to continue.")).font(.footnote)
                        .foregroundStyle(Color.ember).fixedSize(horizontal: false, vertical: true)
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
                Hairline().padding(.top, 3)
            }
        }
    }
}
