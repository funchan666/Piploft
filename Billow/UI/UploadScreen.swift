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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSize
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
                uploadResult(receipt)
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

    private func completed(_ batch: UploadQueue.Batch, jobs: [UploadJob]) -> Bool {
        !jobs.isEmpty && jobs.count == batch.jobs.count && jobs.allSatisfy { $0.state == .complete }
    }

    @ViewBuilder private func uploadResult(_ batch: UploadQueue.Batch) -> some View {
        let archived = batch.added == 0 && batch.jobs.isEmpty
        let jobs = uploads.jobs.filter { batch.jobs.contains($0.id) }
        let finished = completed(batch, jobs: jobs)
        let transferIssue = uploads.error != nil || jobs.count != batch.jobs.count || jobs.contains {
            $0.state == .failed || $0.state == .uncertain || ($0.state == .syncing && $0.problem != nil)
        }
        let attention = !failedImports.isEmpty || transferIssue
        let success = batch.added > 0 && finished && !attention
        let tracking = !finished && !transferIssue && !jobs.isEmpty
        let title = resultTitle(batch, archived: archived, finished: finished, attention: attention)
        VStack(spacing: 12) {
            let height: CGFloat = type.isAccessibilitySize || verticalSize == .compact ? 86 : 144
            VStack(spacing: 12) {
                if success {
                    TransferSuccessArt().frame(maxWidth: 216, maxHeight: height)
                } else {
                    if !tracking || height > 86 {
                        Glyph(name: archived || finished ? "Folder" : "UploadMark", size: 28)
                            .foregroundStyle(attention ? Color.ember : Color.brand)
                            .frame(width: 58, height: 58).background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 18))
                    }
                    if tracking { batchProgress(jobs) }
                }
            }
            .frame(minHeight: tracking || success ? height : 58)
            Text(verbatim: title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(verbatim: destination).font(.body.weight(.medium))
                .lineLimit(type.isAccessibilitySize ? nil : 3).truncationMode(.middle)
            if batch.added > 0 && batch.duplicates > 0 {
                Text(verbatim: L("Already queued or uploaded") + " · \(batch.duplicates)")
                    .font(.subheadline).foregroundStyle(Color.secondaryInk)
            }
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity).padding(.vertical, 12)
        if archived {
            // Clearing history leaves the cloud files and their deduplication receipts intact.
            Button(L("Show in folder"), action: showDestination).buttonStyle(BillowButton(primary: true))
        } else {
            Button(L("View transfers"), action: showTransfers).buttonStyle(BillowButton(primary: true))
            TextAction(L("Done")) { desk.pop() }.frame(maxWidth: .infinity)
            if tracking {
                Text(verbatim: L("You can leave this screen. Track uploads in Transfers."))
                    .font(.subheadline).foregroundStyle(Color.secondaryInk)
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity)
            }
        }
    }

    private func batchProgress(_ jobs: [UploadJob]) -> some View {
        let total = jobs.reduce(0.0) { $0 + Double($1.bytes) }
        let sent = jobs.reduce(0.0) { $0 + $1.progress * Double($1.bytes) }
        let fraction = min(1, max(0, sent / max(1, total)))
        let completedCount = jobs.filter { $0.state == .complete }.count
        let counts = L("Completed") + " · \(completedCount) / \(jobs.count)"
        let status = jobs.count == 1 ? jobs[0].transferStatus : counts
        let percent = min(fraction, 0.99).formatted(.percent.precision(.fractionLength(0)).locale(appLocale))
        return VStack(spacing: 8) {
            Text(verbatim: fraction < 1 ? status + " · " + percent : status)
                .font(.subheadline.weight(.medium)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            Meter(fraction: fraction)
                .animation(reduceMotion ? nil : .linear(duration: 0.14), value: fraction)
        }
        .frame(maxWidth: 280).accessibilityElement(children: .combine)
    }

    private func resultTitle(_ batch: UploadQueue.Batch, archived: Bool, finished: Bool, attention: Bool) -> String {
        if attention { return L("Needs review") }
        if archived || (finished && batch.added == 0) { return L("Already saved to your drive.") }
        if finished { return L("Upload complete.") }
        let count = batch.added > 0 ? batch.added : batch.duplicates
        return L(batch.added > 0 ? "Added to queue" : "Already queued or uploaded") + " · \(count)"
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
                detail(L("Available"), value: drive.availableSpaceLabel)
                if drive.member == false {
                    detail(L("Free upload limit per file"), value: formatBytes(drive.quota.uploadMaximum))
                    detail(L("Upload speed"), value: formatBytes(drive.quota.uploadRate) + "/s")
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Color.hairline).allowsHitTesting(false) }
        ViewThatFits(in: .horizontal) {
            if type < .xxLarge {
                HStack(alignment: .top, spacing: 12) { pickerActions(stacked: true) }
            }
            VStack(spacing: 10) { pickerActions(stacked: false) }
        }
        .disabled(busy || picker || importing)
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

    @ViewBuilder private func pickerActions(stacked: Bool) -> some View {
        pickerAction("Import photos", icon: "PhotoImport", stacked: stacked) { picker = true }
        pickerAction("Import files", icon: "Document", stacked: stacked) { importing = true }
    }

    private func pickerAction(_ key: String, icon: String, stacked: Bool, action: @escaping () -> Void) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        return Button(action: action) {
            layout {
                Glyph(name: icon, size: stacked ? 26 : 22)
                    .foregroundStyle(busy || picker || importing ? Color.secondaryInk : .brand)
                Text(verbatim: L(key)).font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: stacked, vertical: true)
            }
        }.buttonStyle(BillowButton())
    }

    @ViewBuilder private var controls: some View {
        if busy && !submitting {
            VStack(alignment: .leading, spacing: 6) {
                let count = importingCount > 1 ? " · \(importedCount) / \(importingCount)" : ""
                ProgressMessage(line: L("Importing files…") + count)
                if importingCount > 1 {
                    Meter(fraction: Double(importedCount) / Double(importingCount))
                }
            }
        } else {
            if let problem { Text(verbatim: problem).foregroundStyle(Color.ember) }
            if restriction != nil, drive.member == false {
                TextAction(L("See Plus plans")) { desk.openPlans() }
            }
            if !items.isEmpty {
                Button {
                    run(submit: true) { try await enqueue() }
                } label: {
                    HStack(spacing: 10) {
                        if !submitting { Glyph(name: "UploadMark", size: 21) }
                        Text(verbatim: L(submitting ? "Adding to queue…" : (problem == nil ? "Upload files" : "Retry")))
                    }
                }
                .buttonStyle(BillowButton(primary: true, isLoading: submitting))
                .disabled(busy)
            }
        }
        if busy {
            TextAction(L("Cancel"), color: .ember) { operation?.cancel() }
                .frame(maxWidth: .infinity)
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
        let jobs = uploads.jobs.filter { receipt.jobs.contains($0.id) }
        desk.transferScope = completed(receipt, jobs: jobs) ? .completed : .queue
        if desk.tab != .transfers { desk.pop() }
        desk.transfers.removeAll()
        desk.tab = .transfers
    }
}
