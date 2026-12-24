import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// Only temporary copies owned by this screen are removed. The originals stay in Files or Photos.
private final class UploadItem: Identifiable {
    let id = UUID()
    let url: URL
    let bytes: Int64
    private var released = false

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
    func releaseCopy() {
        guard !released else { return }
        do {
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
            released = true
        } catch { /* Retry cleanup on deinit. */ }
    }
    deinit { releaseCopy() }
}

struct UploadScreen: View {
    let parent: Int64
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var uploads: UploadQueue
    @Environment(\.dynamicTypeSize) private var type
    @State private var picker = false
    @State private var importing = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var items: [UploadItem] = []
    @State private var failedImports: [String] = []
    @State private var receipt: UploadQueue.Batch?
    @State private var operation: Task<Void, Never>?
    @State private var submitting = false
    @State private var importingCount = 0
    @State private var importedCount = 0
    @State private var problem: String?
    @State private var restriction: TransferRestriction?
    private var busy: Bool { operation != nil }
    private var total: Int64? { try? items.reduce(Int64(0)) { try Wire.add($0, $1.bytes) } }

    var body: some View {
        Column(spacing: 16) {
            PageHead(title: L("Upload files")).disabled(busy || picker || importing)
            if let receipt {
                VStack(alignment: .leading, spacing: 12) {
                    let archived = receipt.added == 0 && receipt.jobs.isEmpty
                    let title = receipt.added > 0 ? "Added to queue"
                        : (archived ? "Already saved to your drive." : "Already queued or uploaded")
                    HStack(spacing: 12) {
                        Glyph(name: archived ? "Folder" : "Transfer", size: 22)
                            .foregroundStyle(Color.brand).frame(width: 46, height: 44)
                            .background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 12))
                        Text(verbatim: archived ? L(title) : L(title) + " · " + String(receipt.added > 0 ? receipt.added : receipt.duplicates))
                            .font(.headline).accessibilityAddTraits(.isHeader)
                    }
                    if receipt.added > 0 && receipt.duplicates > 0 {
                        Text(verbatim: L("Already queued or uploaded") + " · \(receipt.duplicates)")
                            .font(.subheadline.weight(.medium))
                    }
                    Text(verbatim: destination).font(.body.weight(.medium)).lineLimit(3).truncationMode(.middle)
                    if receipt.added > 0 {
                        Text(verbatim: L("You can leave this screen. Track uploads in Transfers."))
                            .font(.subheadline).foregroundStyle(Color.secondaryInk)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if receipt.added == 0 && receipt.jobs.isEmpty {
                    // Clearing completed records leaves the cloud files and their deduplication receipts intact.
                    Button(L("Show in folder"), action: showDestination).buttonStyle(BillowButton(primary: true))
                } else {
                    Button(L("View transfers"), action: showTransfers).buttonStyle(BillowButton(primary: true))
                    TextAction(L("Done")) { desk.pop() }
                        .frame(maxWidth: .infinity)
                }
            } else {
                selection
            }
            if !failedImports.isEmpty {
                LazyVStack(alignment: .leading, spacing: 4) {
                    SectionLine(title: L("Couldn’t import"), action: busy ? nil : L("Done"), run: { failedImports = [] })
                    ForEach(Array(failedImports.enumerated()), id: \.offset) { _, message in
                        Text(verbatim: message).font(.footnote).foregroundStyle(Color.ember)
                    }
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                guard !urls.isEmpty else { return }
                importItems(urls, name: { _, url in url.lastPathComponent }) { url in
                    let copy = try await FileImport.stage(url, forUpload: true)
                    return try UploadItem(copy: copy)
                }
            } catch { if (error as NSError).code != NSUserCancelledError { problem = error.localizedDescription } }
        }
        .photosPicker(isPresented: $picker, selection: $photos, selectionBehavior: .ordered,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: photos) { _, selection in
            guard !selection.isEmpty else { return }
            photos = []
            importItems(selection, name: { index, _ in
                String(format: L("Photo or video %@"), locale: appLocale, String(index + 1))
            }) { photo in
                guard let picked = try await photo.loadTransferable(type: PickedMedia.self) else {
                    throw Issue("This file could not be imported.")
                }
                return try UploadItem(copy: picked.url)
            }
        }
        .onChange(of: drive.member) { _, plus in
            if plus == true && restriction != nil { restriction = nil; problem = nil }
        }
        .onDisappear { if !submitting { operation?.cancel() } }
    }

    private var destination: String {
        parent == 0 ? L("My drive") : drive.inventory?.nodes[parent]?.name ?? "#\(parent)"
    }

    @ViewBuilder private var selection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Glyph(name: "Folder", size: 22).foregroundStyle(Color.brand)
                    .frame(width: 46, height: 44).background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: L("Destination")).font(.footnote).foregroundStyle(Color.secondaryInk)
                    Text(verbatim: destination).font(.headline).lineLimit(type.isAccessibilitySize ? nil : 3)
                        .truncationMode(.middle)
                }
            }.accessibilityElement(children: .combine)
            Hairline()
            VStack(alignment: .leading, spacing: 8) {
                detail(L("Available"), value: drive.remaining.map(formatBytes) ?? L("Checking space"))
                if drive.member == false {
                    detail(L("Free upload limit per file"), value: formatBytes(drive.quota.uploadMaximum))
                    detail(L("Upload speed"), value: formatBytes(drive.quota.uploadRate) + "/s")
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Color.hairline).allowsHitTesting(false) }
        let layout = type >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            pickerAction("Import photos") { picker = true }
            pickerAction("Import files") { importing = true }
        }.disabled(busy || picker || importing)
        if !items.isEmpty {
            detail(L("Selected") + " · \(items.count)", value: total.map(formatBytes) ?? L("Size unavailable"))
        }
        controls
        if !items.isEmpty {
            LazyVStack(spacing: 0) {
                ForEach(items) { file in
                    fileRow(file)
                    Hairline()
                }
            }
        }
    }

    private func detail(_ label: String, value: String) -> some View {
        let title = Text(verbatim: label).foregroundStyle(Color.secondaryInk)
        let amount = Text(verbatim: value).fontWeight(.semibold).monospacedDigit()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                title
                Spacer(minLength: 0)
                amount
            }
            VStack(alignment: .leading, spacing: 3) { title; amount }
        }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }

    private func pickerAction(_ key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: L(key))
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }.buttonStyle(BillowButton())
    }

    @ViewBuilder private var controls: some View {
        if busy {
            VStack(alignment: .leading, spacing: 0) {
                let count = importingCount > 1 ? " · \(importedCount) / \(importingCount)" : ""
                ProgressMessage(line: submitting ? L("Adding to queue…") : L("Working…") + count)
                TextAction(L("Cancel"), color: .ember) { operation?.cancel() }
            }
        } else {
            if let problem { Text(verbatim: problem).foregroundStyle(Color.ember) }
            if restriction != nil, drive.member == false {
                TextAction(L("See Plus plans")) { desk.openPlans() }
            }
            if !items.isEmpty {
                Button(L(problem == nil ? "Upload files" : "Retry")) {
                    run(submit: true) { try await enqueue() }
                }.buttonStyle(BillowButton(primary: true))
            }
        }
    }

    private func fileRow(_ file: UploadItem) -> some View {
        let name = file.url.lastPathComponent
        let layout = type >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        let exceeds = drive.member == false && (file.bytes > drive.quota.uploadMaximum || drive.quota.uploadRate == 0)
        return layout {
            HStack(spacing: 12) {
                FileBadge(item: Entry(id: file.id.uuidString, name: name, kind: .resolve(name)))
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: name).font(.body.weight(.medium)).lineLimit(type.isAccessibilitySize ? nil : 3)
                        .truncationMode(.middle)
                    Text(verbatim: formatBytes(file.bytes)).font(.footnote).monospacedDigit().foregroundStyle(Color.secondaryInk)
                    if exceeds { Text(verbatim: L("Upload limit reached.")).font(.footnote).foregroundStyle(Color.ember) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.accessibilityElement(children: .combine)
            TextAction(L("Remove"), color: .ember) {
                file.releaseCopy()
                items.removeAll { $0.id == file.id }
                problem = nil
                restriction = nil
            }.disabled(busy).accessibilityLabel(Text(verbatim: L("Remove from selection") + ", " + name))
        }.padding(.vertical, 10)
    }

    private func importItems<Source>(_ selection: [Source], name: @escaping (Int, Source) -> String,
                                     load: @escaping (Source) async throws -> UploadItem) {
        run {
            failedImports = []
            importingCount = selection.count
            importedCount = 0
            defer { importingCount = 0; importedCount = 0 }
            for (index, source) in selection.enumerated() {
                try drive.api.check()
                defer { importedCount += 1 }
                do {
                    let item = try await load(source)
                    try drive.api.check()
                    items.append(item)
                } catch {
                    try drive.api.check()
                    failedImports.append(name(index, source) + " — " + error.localizedDescription)
                }
            }
        }
    }

    private func run(submit: Bool = false, _ work: @escaping @MainActor () async throws -> Void) {
        guard !busy, !desk.transferBusy, receipt == nil else { return }
        submitting = submit
        desk.transferBusy = true
        restriction = nil
        problem = nil
        operation = Task { @MainActor in
            defer {
                operation = nil
                submitting = false
                desk.transferBusy = false
            }
            do { try await work() }
            catch is CancellationError {
                if submit, !Task.isCancelled, drive.api.active { problem = L("Upload failed. Try again.") }
            } catch let limit as TransferRestriction {
                restriction = limit
                problem = L(limit == .space ? "There is not enough cloud space." : "Upload limit reached.")
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private func enqueue() async throws {
        guard !items.isEmpty else { return }
        guard Settings.value("uploadHost") != nil else { throw Issue("Cloud upload is currently unavailable.") }
        let selection = items.map { UploadSelection(url: $0.url, bytes: $0.bytes) }
        receipt = try await uploads.enqueue(selection, parent: parent)
        // The queue owns its copies now. A rejected handoff leaves all staged files available to retry.
        for item in items { item.releaseCopy() }
        items.removeAll()
    }

    private func showDestination() {
        guard desk.currentPage == .upload(parent) else { return }
        if desk.tab == .transfers, desk.transfers.count == 1 {
            desk.transfers = [.cloud(parent, destination)]
        } else {
            desk.pop()
        }
    }

    private func showTransfers() {
        guard let receipt, desk.currentPage == .upload(parent) else { return }
        let matches = uploads.jobs.filter { receipt.jobs.contains($0.id) }
        let finished = !matches.isEmpty && matches.allSatisfy { $0.state == .complete }
        desk.transferScope = finished ? .completed : .queue
        if desk.tab != .transfers { desk.pop() }
        desk.transfers.removeAll()
        desk.tab = .transfers
    }
}
