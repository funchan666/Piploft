import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// Only temporary copies owned by this screen are removed. The originals stay in Files or Photos.
private final class UploadItem: Identifiable {
    let id = UUID()
    let url: URL
    let bytes: Int64
    var checkpoint: CloudUploadCheckpoint?

    init(copy: URL) throws {
        do {
            let values = try copy.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0,
                  size <= TransferLimits.partSize * TransferLimits.maxParts else { throw UploadFailure.invalidFile }
            bytes = Int64(size)
            url = copy
        } catch {
            try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
            throw error
        }
    }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    static func stage(_ original: URL) async throws -> UploadItem {
        let scoped = original.startAccessingSecurityScopedResource()
        defer { if scoped { original.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let copy = directory.appendingPathComponent(original.lastPathComponent)
            var coordinationError: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(readingItemAt: original, options: [], error: &coordinationError) { local in
                do {
                    guard try local.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw UploadFailure.invalidFile
                    }
                    try fm.copyItem(at: local, to: copy)
                } catch { copyError = error }
            }
            if let failure = coordinationError { throw failure }
            if let failure = copyError { throw failure }
            try Task.checkCancellation()
            return try UploadItem(copy: copy)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
}

struct UploadScreen: View {
    let parent: Int64
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var desk: Desk
    @Environment(\.dynamicTypeSize) private var type
    @State private var picker = false
    @State private var importing = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var items: [UploadItem] = []
    @State private var current = 0
    @State private var progress = 0.0
    @State private var sent: Int64 = 0
    @State private var operation: Task<Void, Never>?
    @State private var problem: String?
    @State private var restriction: TransferRestriction?
    @State private var uncertain = false
    @State private var transferring: UUID?
    private var busy: Bool { operation != nil }
    private var total: Int64? { try? items.dropFirst(current).reduce(Int64(0)) { try Wire.add($0, $1.bytes) } }

    var body: some View {
        Column {
            PageHead(title: L("Upload files")).disabled(busy)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L("Destination")).font(.caption).foregroundStyle(Color.secondaryInk)
                Text(verbatim: parent == 0 ? L("My drive") : drive.inventory?.nodes[parent]?.name ?? "#\(parent)")
                    .font(.title2.weight(.semibold))
                Text(verbatim: L("Available") + " · " + (drive.remaining.map(formatBytes) ?? L("Checking space")))
                if drive.member == false {
                    Text(verbatim: L("Free upload limit per file") + " · " + formatBytes(drive.quota.uploadMaximum))
                    Text(verbatim: L("Upload speed") + " · " + formatBytes(drive.quota.uploadRate) + "/s")
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 18))
            if !busy && !uncertain {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 20) { pickers }.fixedSize(horizontal: true, vertical: true)
                    VStack(alignment: .leading, spacing: 0) { pickers }
                }
            }
            if !items.isEmpty {
                SectionLine(title: L("Selected") + " · \(items.count - current) · " + (total.map(formatBytes) ?? L("Size unavailable")))
            }
            controls
            if !items.isEmpty {
                let completed = Set(items.prefix(current).map(\.id))
                LazyVStack(spacing: 0) {
                    ForEach(items) { file in
                        fileRow(file, completed: completed.contains(file.id))
                        Hairline()
                    }
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                guard !urls.isEmpty else { return }
                run {
                    var copies: [UploadItem] = []
                    for url in urls {
                        try Task.checkCancellation()
                        copies.append(try await UploadItem.stage(url))
                    }
                    try Task.checkCancellation()
                    append(copies)
                }
            } catch { if (error as NSError).code != NSUserCancelledError { problem = error.localizedDescription } }
        }
        .photosPicker(isPresented: $picker, selection: $photos, selectionBehavior: .ordered,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: photos) { _, selection in
            guard !selection.isEmpty else { return }
            photos = []
            run {
                var copies: [UploadItem] = []
                for photo in selection {
                    try Task.checkCancellation()
                    guard let picked = try await photo.loadTransferable(type: PickedMedia.self) else {
                        throw Issue("This file could not be imported.")
                    }
                    copies.append(try UploadItem(copy: picked.url))
                }
                try Task.checkCancellation()
                append(copies)
            }
        }
        .onDisappear { operation?.cancel() }
    }

    @ViewBuilder private var pickers: some View {
        TextAction(L("Import photos")) { picker = true }
        TextAction(L("Import files")) { importing = true }
    }

    @ViewBuilder private var controls: some View {
        if busy {
            if let transferring, let file = items.first(where: { $0.id == transferring }) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: file.url.lastPathComponent).font(.headline).lineLimit(2)
                    Meter(fraction: progress)
                    Text(verbatim: "\(current + 1) / \(items.count) · " + formatBytes(sent) + " / " + formatBytes(file.bytes))
                        .monospacedDigit().font(.footnote).foregroundStyle(Color.secondaryInk)
                }
            } else { ProgressMessage(line: L("Working…")) }
            TextAction(L("Cancel")) { operation?.cancel() }
        } else {
            if let problem { Text(verbatim: problem).foregroundStyle(Color.ember) }
            if restriction != nil, drive.member == false {
                TextAction(L("See Plus plans")) { desk.openPlans() }
            }
            if !uncertain, current < items.count {
                Button(L(problem == nil ? "Upload files" : "Retry")) {
                    run { try await send() }
                }.buttonStyle(BillowButton(primary: true))
            }
            if uncertain { TextAction(L("Done")) { desk.pop() } }
        }
    }

    private func fileRow(_ file: UploadItem, completed: Bool) -> some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        let exceeds = !completed && drive.member == false && (file.bytes > drive.quota.uploadMaximum || drive.quota.uploadRate == 0)
        return layout {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: file.url.lastPathComponent).lineLimit(2)
                Text(verbatim: completed ? L("Done") : formatBytes(file.bytes))
                    .font(.footnote).monospacedDigit().foregroundStyle(Color.secondaryInk)
                if exceeds { Text(verbatim: L("Upload limit reached.")).font(.footnote).foregroundStyle(Color.ember) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if !busy, !uncertain, !completed {
                TextAction(L("Remove from selection"), color: .ember) {
                    items.removeAll { $0.id == file.id }
                    problem = nil
                    restriction = nil
                }.accessibilityLabel(Text(verbatim: L("Remove from selection") + ", " + file.url.lastPathComponent))
            }
        }.padding(.vertical, 8)
    }

    private func append(_ copies: [UploadItem]) {
        items.append(contentsOf: copies)
        progress = 0
        sent = 0
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy, !desk.transferBusy else { return }
        desk.transferBusy = true
        restriction = nil
        problem = nil
        operation = Task { @MainActor in
            defer { operation = nil; transferring = nil; desk.transferBusy = false }
            do { try await work() }
            catch is CancellationError {}
            catch let limit as TransferRestriction {
                restriction = limit
                problem = L(limit == .space ? "There is not enough cloud space." : "Upload limit reached.")
            } catch UploadFailure.confirmationUncertain {
                uncertain = true
                problem = UploadFailure.confirmationUncertain.localizedDescription
                drive.invalidate()
                await drive.refresh()
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private func preflight(_ pending: ArraySlice<UploadItem>) async throws -> (TransferLimits, Int64) {
        let snapshot = try await drive.accountSnapshot()
        guard let capacity = drive.capacity, let available = drive.remaining else {
            throw Issue("Your storage usage could not be confirmed.")
        }
        try snapshot.inventory.destination(parent, limit: capacity)
        let limits = TransferLimits(plus: snapshot.member, quota: drive.quota)
        var required: Int64 = 0
        for file in pending {
            try limits.checkUpload(size: file.bytes)
            required = try Wire.add(required, file.bytes)
        }
        guard required <= available else { throw TransferRestriction.space }
        return (limits, available)
    }

    private func send() async throws {
        guard Settings.value("uploadHost") != nil else { throw Issue("Cloud upload is currently unavailable.") }
        try await drive.exclusiveWrite {
            while current < items.count {
                try Task.checkCancellation()
                let item = items[current]
                let (limits, free) = try await preflight(items[current...])
                transferring = item.id
                progress = 0
                sent = 0
                let id = try await drive.api.uploadCloudFile(
                    file: item.url, name: item.url.lastPathComponent, owner: drive.api.owner,
                    parentID: parent, limits: limits, available: free,
                    checkpoint: item.checkpoint, remember: { item.checkpoint = $0 },
                    preflight: { size in
                        guard size == item.bytes else { throw UploadFailure.changedFile }
                        _ = try await preflight(items[current...current])
                    },
                    transferred: { if transferring == item.id { sent = max(sent, $0) } },
                    progress: { if transferring == item.id { progress = max(progress, $0) } })
                transferring = nil
                current += 1
                drive.invalidate()
                let stamp = SaveStamp(node: id, name: item.url.lastPathComponent, date: Date(), bytes: item.bytes)
                do {
                    try drive.editIndex { state in
                        state.saved.removeAll { $0.node == id }
                        state.saved.insert(stamp, at: 0)
                    }
                    let updated = try await drive.refreshInventory()
                    guard updated.nodes[id]?.parent == parent else { throw UploadFailure.confirmationUncertain }
                } catch { throw UploadFailure.confirmationUncertain }
            }
        }
        if drive.api.active, !Task.isCancelled, desk.currentPage == .upload(parent) {
            desk.pop()
            desk.notice = L("Upload complete.")
        }
    }
}
