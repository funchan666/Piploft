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

struct FilesScreen: View {
    @EnvironmentObject var desk: Desk
    @State private var location = FileLocation.cloud
    @State private var refresh = 0
    var body: some View {
        Column(header: ShelfHeader(showsSearch: true) {
            ViewSwitcher(values: FileLocation.allCases, selection: $location) {
                L($0 == .cloud ? "My drive" : "On this device")
            }
        }) {
            if location == .cloud {
                CloudDirectory(parent: 0, refresh: refresh, visible: desk.tab == .files)
            } else {
                LocalDirectory()
            }
        }.refreshable { if location == .cloud { refresh += 1 } }
    }
}

struct CloudScreen: View {
    let parent: Int64
    let title: String
    @State private var refresh = 0
    var body: some View {
        Column {
            PageHead(title: title)
            CloudDirectory(parent: parent, refresh: refresh, visible: true)
        }.refreshable { refresh += 1 }
    }
}

private struct CloudDirectory: View {
    let parent: Int64
    let refresh: Int
    let visible: Bool
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @State private var rows: [Entry] = []
    @State private var problem: String?
    @State private var loading = true
    @State private var retry = 0
    @State private var order: DirectoryOrder = .original

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if parent == 0 {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: L("Available")).font(.subheadline).foregroundStyle(Color.secondaryInk)
                    Text(verbatim: drive.remaining.map(formatBytes) ?? L("Checking space"))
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
                        Glyph(name: "Transfer", size: 18)
                        Text(verbatim: L("Upload files"))
                    }
                }.buttonStyle(BillowButton(primary: true)).padding(.bottom, 12)
            }
            if !loading && problem == nil && rows.isEmpty {
                EmptyShelf(
                    parent == 0 ? "BillowDrive" : "FileStack",
                    title: L(parent == 0 ? "Your drive is empty" : "This folder is empty"),
                    detail: L("Create a folder or save files from a share."),
                    actionTitle: L("New folder"), action: createFolder)
            } else {
                if rows.count > 1 {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        TextAction(L("Sort by") + " · " + order.title) {
                            desk.note(L("Sort by"), "", DirectoryOrder.allCases.map { option in
                                Choice(option.title, primary: option == order) {
                                    order = option
                                    desk.panel = nil
                                }
                            } + [desk.cancel])
                        }
                        Spacer(minLength: 0)
                        TextAction(L("New folder"), createFolder)
                    }
                } else {
                    SectionLine(title: L("Cloud files"), action: L("New folder"), run: createFolder)
                }
                if let problem { Problem(message: problem) { retry += 1 } }
                if loading { ProgressMessage(line: L("Loading files…")) }
            }
            LazyVStack(spacing: 0) {
                ForEach(order.arrange(rows)) { row in
                    EntryRow(
                        item: row, subtitle: locked(row) ? L("Locked") + " · " + row.displaySize : row.displaySize,
                        open: { open(row) }, trailing: { desk.folderOptions(row) })
                }
            }
        }.task(id: "\(parent):\(drive.revision):\(refresh):\(retry):\(visible)") {
            guard visible else { return }
            loading = true
            problem = nil
            do {
                let list = try await drive.reader.tree(parent: parent)
                try Task.checkCancellation()
                rows = list
                problem = nil
                loading = false
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                loading = false
            }
        }
    }
    private func createFolder() {
        desk.panel = .name(L("New folder"), "") { name in
            desk.panel = nil
            desk.activity { try await drive.change(.create(name, parent)) }
        }
    }
    private func locked(_ row: Entry) -> Bool {
        guard let limit = drive.capacity, let id = row.node else { return false }
        return (try? drive.inventory?.locked(id, limit: limit)) == true
    }
    private func open(_ row: Entry) {
        if row.kind == .folder, let id = row.node {
            if locked(row) {
                desk.notice = L("This file is locked.")
                return
            }
            desk.push(.cloud(id, row.name))
        } else {
            desk.open(row, queue: order.arrange(rows).filter { $0.kind != .folder && !locked($0) })
        }
    }
}

struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL
}
struct Exporter: UIViewControllerRepresentable {
    var url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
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
            do { try device.importFiles(result.get()) } catch {
                if (error as NSError).code != NSUserCancelledError { desk.notice = error.localizedDescription }
            }
        }.photosPicker(
            isPresented: $photoPicker, selection: $photos, maxSelectionCount: 20,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: photos) { _, selection in
            guard !selection.isEmpty else { return }
            desk.activity {
                defer { photos = [] }
                for photo in selection {
                    guard let picked = try await photo.loadTransferable(type: PickedMedia.self) else {
                        throw Issue("This file could not be imported.")
                    }
                    defer { try? FileManager.default.removeItem(at: picked.url.deletingLastPathComponent()) }
                    try device.importFiles([picked.url])
                }
            }
        }.sheet(item: $export) { item in Exporter(url: item.url) }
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
                    export = ExportFile(url: device.url(file))
                })
            if file.entry.kind == .video {
                choices.append(
                    Choice(L("Save video to Photos")) {
                        desk.panel = nil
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
private enum TransferScope: CaseIterable, Hashable { case queue, completed }

struct TransfersScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var device: DeviceLibrary
    @State private var scope = TransferScope.queue
    private var completed: [Transfer] { device.book.transfers.filter { $0.state == .complete } }
    private var queued: [Transfer] { device.book.transfers.filter { $0.state != .complete } }
    var body: some View {
        Column(header: ShelfHeader {
            ViewSwitcher(values: TransferScope.allCases, selection: $scope) { scope in
                let rows = scope == .queue ? queued : completed
                let name = L(scope == .queue ? "Queue" : "Completed")
                return rows.isEmpty ? name : name + " · " + String(rows.count)
            }
        }) {
            if let issue = device.error { Text(verbatim: issue).font(.subheadline).foregroundStyle(Color.ember) }
            if scope == .queue {
                if queued.isEmpty {
                    if device.error == nil {
                        EmptyShelf(
                            "Transfer", title: L(completed.isEmpty ? "No downloads yet" : "No queued downloads"),
                            detail: L("Download files from your drive to use them offline."),
                            actionTitle: L(completed.isEmpty ? "Browse files" : "View completed downloads")
                        ) {
                            if completed.isEmpty { desk.push(.cloud(0, L("My drive"))) } else { scope = .completed }
                        }
                    }
                } else {
                    ForEach([Transfer.State.active, .failed], id: \.rawValue) { state in
                        let group = queued.filter { $0.state == state }
                        if !group.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                SectionLine(title: L(state == .active ? "In progress" : "Failed"))
                                ForEach(group) { row in transferRow(row) }
                            }
                        }
                    }
                }
            } else if completed.isEmpty {
                if device.error == nil {
                    EmptyShelf(
                        "Transfer", title: L("No completed downloads"),
                        detail: L("Open finished downloads here, even when you’re offline."),
                        actionTitle: L(queued.isEmpty ? "Browse files" : "View download queue")
                    ) {
                        if queued.isEmpty { desk.push(.cloud(0, L("My drive"))) } else { scope = .queue }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: L("Open offline file"), action: L("Clear records")) { device.clearCompleted() }
                    ForEach(completed) { row in transferRow(row) }
                }
            }
        }
    }
    @ViewBuilder private func transferRow(_ row: Transfer) -> some View {
        if row.state == .complete {
            EntryRow(
                item: row.source, format: row.packagePath != nil ? "HLS" : nil,
                open: {
                    if let file = device.book.files.first(where: { $0.id == row.localID }) {
                        let files = Dictionary(device.book.files.map { ($0.id, $0.entry) }, uniquingKeysWith: { a, _ in a })
                        let queue = completed.compactMap { event in event.localID.flatMap { files[$0] } }
                        desk.open(file.entry, queue: queue)
                    }
                })
        } else {
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    FileBadge(item: row.source, format: row.fraction != nil || row.packagePath != nil ? "HLS" : nil)
                    VStack(alignment: .leading, spacing: 7) {
                        Text(verbatim: row.source.name).font(.body.weight(.medium)).lineLimit(2)
                        if row.state == .failed {
                            Text(verbatim: row.problem ?? L("Download interrupted. Retry to continue.")).font(.caption)
                                .foregroundStyle(Color.ember)
                        } else {
                            if let f = row.fraction
                                ?? row.expected.flatMap({ $0 > 0 ? Double(row.received) / Double($0) : nil })
                            {
                                Meter(fraction: f)
                            }
                            Group {
                                if let fraction = row.fraction {
                                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                                } else {
                                    let received = formatBytes(row.received)
                                    Text(verbatim: row.expected.map { received + " / " + formatBytes($0) } ?? received)
                                }
                            }.font(.caption).monospacedDigit().foregroundStyle(Color.secondaryInk)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if row.state == .failed {
                        TextAction(L("Retry")) {
                            desk.activity { try await device.download(row.source, retry: row.id) }
                        }
                    }
                }.padding(.vertical, 12)
                Hairline().padding(.leading, 56)
            }
        }
    }
}
