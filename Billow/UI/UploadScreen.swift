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
    private enum Anchor { case result, problem }
    let parent: Int64
    @State private var chosenParent: Int64?
    private var target: Int64 { chosenParent ?? parent }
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
    private var selectionDisabled: Bool { busy || desk.transferBusy || picker || importing }
    private var limits: TransferLimits? {
        guard drive.member == false || (drive.member == nil && restriction == .upload) else { return nil }
        return TransferLimits(plus: false, quota: drive.quota)
    }
    private var firstOversized: UUID? {
        guard let limits, !limits.requiresPlusForUploads else { return nil }
        return items.first { !limits.allowsUpload(size: $0.bytes) }?.id
    }
    private var needsPlus: Bool { limits?.requiresPlusForUploads == true || firstOversized != nil }
    private var total: Int64? { try? items.reduce(Int64(0)) { try Wire.add($0, $1.bytes) } }

    var body: some View {
        GeometryReader { geometry in
            // A long selection keeps its action within reach. On a short viewport
            // or at large text sizes let the controls scroll with the list.
            let pinned = geometry.size.height >= 540 && verticalSize != .compact && type < .xxLarge
            VStack(spacing: 0) {
                ScrollViewReader { scroll in
                    Column(width: 640, spacing: 16,
                           header: PageHead(title: L("Upload files")).disabled(busy || picker || importing)) {
                        if let receipt {
                            VStack(spacing: 16) { uploadResult(receipt) }.id(Anchor.result)
                            importFailures
                        } else {
                            selection
                            importFailures
                            selectedFiles
                            if !pinned { controls(pinned: false) }
                        }
                    }
                    .onChange(of: busy ? nil : firstOversized) { _, fileID in
                        if let fileID, receipt == nil {
                            scroll.scrollTo(fileID, anchor: .center)
                        }
                    }
                    .onChange(of: problem) { _, message in
                        if message != nil { scroll.scrollTo(Anchor.problem, anchor: .center) }
                    }
                    .onChange(of: receipt != nil) { _, accepted in
                        if accepted { scroll.scrollTo(Anchor.result, anchor: .top) }
                    }
                }
                if pinned && receipt == nil && (busy || !items.isEmpty) {
                    controls(pinned: true).pinnedFileActions(in: geometry, width: 640)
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
            } catch { if (error as NSError).code != NSUserCancelledError { problem = error.userMessage } }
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
        target == 0 ? L("My drive") : drive.inventory?.nodes[target]?.name ?? L("Destination")
    }

    @ViewBuilder private var importFailures: some View {
        if !failedImports.isEmpty {
            LazyVStack(alignment: .leading, spacing: 6) {
                let count = failedImports.count.formatted(.number.locale(appLocale))
                SectionLine(title: L("Couldn’t import") + " · " + count, action: busy ? nil : L("Done")) {
                    failedImports = []
                }
                ForEach(Array(failedImports.enumerated()), id: \.offset) { index, message in
                    if index > 0 { Hairline() }
                    Text(verbatim: message).font(.subheadline).foregroundStyle(Color.ember)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 4)
                }
            }
        }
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
                    TransferSuccessArt().frame(maxWidth: 156, maxHeight: height)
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
            Text(verbatim: title).font(.title2.weight(.semibold))
                .foregroundStyle(attention ? Color.ember : Color.ink).accessibilityAddTraits(.isHeader)
            Text(verbatim: destination).font(.body.weight(.medium))
                .lineLimit(type.isAccessibilitySize ? nil : 3).truncationMode(.middle)
            if success {
                let count = batch.added.formatted(.number.locale(appLocale))
                Text(verbatim: L("Files") + " · " + count + " · " + formatBytes(batch.addedBytes))
                    .monospacedDigit().foregroundStyle(Color.secondaryInk)
            }
            if batch.added > 0 && batch.duplicates > 0 {
                Text(verbatim: L("Already queued or uploaded") + " · " + batch.duplicates.formatted(.number.locale(appLocale)))
                    .font(.subheadline).foregroundStyle(Color.secondaryInk)
            }
            if tracking {
                Text(verbatim: L("You can leave this screen. Track uploads in Transfers."))
                    .font(.subheadline).foregroundStyle(Color.secondaryInk).frame(maxWidth: 310)
            }
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity).padding(.vertical, 12)
        if archived {
            // Clearing history leaves the cloud files and their deduplication receipts intact.
            Button(L("Show in folder"), action: showDestination).buttonStyle(BillowButton(primary: true))
        } else {
            Button(L("View transfers"), action: showTransfers).buttonStyle(BillowButton(primary: true))
            Button(L("Done")) { desk.pop() }.buttonStyle(BillowButton())
        }
    }

    private func batchProgress(_ jobs: [UploadJob]) -> some View {
        let total = jobs.reduce(0.0) { $0 + Double($1.bytes) }
        let sent = jobs.reduce(0.0) { $0 + $1.progress * Double($1.bytes) }
        let fraction = min(1, max(0, sent / max(1, total)))
        let pending = jobs.filter { $0.state != .complete }
        let status: String
        if pending.contains(where: { $0.state == .uploading && $0.sent < $0.bytes }) {
            status = L("Uploading")
        } else if let active = pending.first(where: { $0.state != .paused && $0.state != .queued }) {
            status = active.transferStatus
        } else if let queued = pending.first(where: { $0.state == .queued }) {
            status = queued.transferStatus
        } else {
            status = L(pending.isEmpty ? "Completed" : "Paused")
        }
        let percent = min(fraction, 0.99).formatted(.percent.precision(.fractionLength(0)).locale(appLocale))
        return VStack(spacing: 8) {
            Text(verbatim: fraction > 0 && fraction < 1 ? status + " · " + percent : status)
                .font(.subheadline.weight(.medium)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            Meter(fraction: fraction)
                .animation(reduceMotion ? nil : .linear(duration: 0.14), value: fraction)
        }
        .frame(maxWidth: 280).accessibilityElement(children: .combine)
    }

    private func resultTitle(_ batch: UploadQueue.Batch, archived: Bool, finished: Bool, attention: Bool) -> String {
        if attention { return L("Needs review") }
        if archived || (finished && batch.added == 0) { return L("Already saved to your drive.") }
        if finished { return L("Upload complete") }
        let count = batch.added > 0 ? batch.added : batch.duplicates
        return L(batch.added > 0 ? "Added to queue" : "Already queued or uploaded") + " · " + count.formatted(.number.locale(appLocale))
    }

    private var destinationLabel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: L("Destination")).font(.subheadline.weight(.medium)).foregroundStyle(Color.secondaryInk)
            Text(verbatim: destination).font(.title2.weight(.semibold)).tracking(-0.4)
                .lineLimit(type.isAccessibilitySize ? nil : 3).truncationMode(.middle)
            Text(verbatim: L("Available") + " · " + drive.availableSpaceLabel)
                .font(.subheadline).foregroundStyle(Color.secondaryInk).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var selection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                desk.panel = .destination(FolderPickerRequest(title: L("Destination"), initial: target) { folder in
                    chosenParent = folder
                    desk.panel = nil
                    restriction = nil
                    problem = nil
                })
            } label: {
                HStack(spacing: 12) {
                    ViewThatFits(in: .horizontal) {
                        if type < .xxLarge && verticalSize != .compact {
                            HStack(spacing: 12) {
                                destinationLabel.frame(minWidth: 166, idealWidth: 166, maxWidth: .infinity, alignment: .leading)
                                BillowIllustration("UploadPaper")
                                    .frame(width: 96, height: 72).accessibilityHidden(true)
                            }
                        }
                        destinationLabel
                    }
                    Glyph(name: "Back", size: 12, forward: true).foregroundStyle(Color.brand)
                }
                .contentShape(Rectangle()).multilineTextAlignment(.leading)
            }.buttonStyle(BillowPress()).disabled(selectionDisabled)
            if let limits {
                Hairline()
                if limits.requiresPlusForUploads {
                    Text(verbatim: L("Uploads require Plus.")).font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        detail(L("Free upload limit per file"), value: formatBytes(drive.quota.uploadMaximum))
                        detail(L("Upload speed"), value: formatBytes(drive.quota.uploadRate) + "/s")
                    }
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .billowFrost(radius: 20)

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { pickerActions(compact: true) }
            VStack(spacing: 10) { pickerActions(compact: false) }
        }
        .disabled(selectionDisabled)

        if !busy && desk.transferBusy {
            ProgressMessage(line: L("Another change is in progress."))
        } else if let problem {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: problem).font(.subheadline.weight(.medium)).foregroundStyle(Color.ember)
                    .fixedSize(horizontal: false, vertical: true)
                if restriction == .space {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 20) { spaceActions.fixedSize() }
                        VStack(alignment: .leading, spacing: 4) { spaceActions }
                    }
                }
            }.id(Anchor.problem)
        }
    }

    @ViewBuilder private var spaceActions: some View {
        TextAction(L("Clean up")) { desk.push(.storage(.largest)) }
        if drive.member == false {
            TextAction(L("See Plus plans")) { desk.openPlans() }
        }
    }

    @ViewBuilder private var selectedFiles: some View {
        if !items.isEmpty {
            LazyVStack(spacing: 0) {
                ForEach(items) { file in
                    fileRow(file).id(file.id)
                        .overlay(alignment: .bottom) { Hairline().padding(.leading, 58) }
                }
            }
        }
    }

    private func detail(_ label: String, value: String) -> some View {
        let title = Text(verbatim: label).foregroundStyle(Color.secondaryInk)
        let amount = Text(verbatim: value).fontWeight(.semibold).monospacedDigit()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                title.fixedSize()
                Spacer(minLength: 0)
                amount.fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) { title; amount }
        }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func pickerActions(compact: Bool) -> some View {
        pickerAction("Photos & videos", icon: "PhotoImport", compact: compact) { picker = true }
        pickerAction("Import files", icon: "Document", compact: compact) { importing = true }
    }

    private func pickerAction(_ key: String, icon: String, compact: Bool, action: @escaping () -> Void) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        let face = RoundedRectangle(cornerRadius: 17, style: .continuous)
        return Button(action: action) {
            layout {
                Glyph(name: icon, size: compact ? 26 : 22).frame(width: 28)
                    .foregroundStyle(selectionDisabled ? Color.secondaryInk : .brand)
                Text(verbatim: L(key)).font(.subheadline.weight(.semibold))
                    .foregroundStyle(selectionDisabled ? Color.secondaryInk : .ink)
                    .multilineTextAlignment(compact ? .center : .leading)
                    .fixedSize(horizontal: compact, vertical: true)
                if !compact {
                    Spacer(minLength: 0)
                    Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.secondaryInk)
                }
            }
            .padding(.horizontal, compact ? 10 : 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: compact ? 88 : 56, alignment: compact ? .center : .leading)
            .controlGlass(in: face, interactive: !selectionDisabled, tint: selectionDisabled ? nil : Color.brand.opacity(0.055))
            .contentShape(face)
        }.buttonStyle(BillowPress())
    }

    @ViewBuilder private func controls(pinned: Bool) -> some View {
        if busy || !items.isEmpty {
            let cancel = TextAction(L("Cancel"), color: .ember) { operation?.cancel() }
                .frame(maxWidth: .infinity)
            VStack(spacing: 8) {
                // A second tap at the submit position must not land on Cancel
                // when the pinned bar grows upward during handoff.
                if busy && submitting && pinned { cancel }
                if busy && !submitting {
                    let count = importingCount > 1
                        ? " · " + importedCount.formatted(.number.locale(appLocale)) + " / " + importingCount.formatted(.number.locale(appLocale))
                        : ""
                    ProgressMessage(line: L("Importing files…") + count)
                    if importingCount > 1 {
                        Meter(fraction: Double(importedCount) / Double(importingCount))
                            .animation(reduceMotion ? nil : .linear(duration: 0.14), value: importedCount)
                    }
                } else if !items.isEmpty {
                    submitControls
                }
                if busy && (!submitting || !pinned) { cancel }
            }
            .fileActionCard()
        }
    }

    private var submitControls: some View {
        let count = String(format: L("%@ selected"), locale: appLocale,
                           items.count.formatted(.number.locale(appLocale)))
        let upgrade = !submitting && needsPlus
        let title = upgrade ? "Upgrade to Plus" : submitting ? "Adding to queue…" : problem == nil ? "Upload files" : "Retry"
        return VStack(alignment: .leading, spacing: 12) {
            SelectionSummary(count: count, size: total.map(formatBytes) ?? L("Size unavailable"))
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(items.count)))
                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: items.count)
            Button {
                guard !selectionDisabled else { return }
                if needsPlus { desk.openPlans(); return }
                run(submit: true) { try await enqueue() }
            } label: {
                Text(verbatim: L(title)).frame(maxWidth: .infinity)
            }
            .buttonStyle(BillowButton(primary: true, isLoading: upgrade ? nil : submitting))
            .disabled(selectionDisabled)
            .accessibilityIdentifier(upgrade ? "upload.upgrade" : "upload.submit")
        }
    }

    private func fileRow(_ file: UploadItem) -> some View {
        let name = file.url.lastPathComponent
        let warning = limits?.requiresPlusForUploads == true ? nil : limits?.uploadWarning(for: file.bytes)
        let entry = Entry(id: file.id.uuidString, name: name, kind: .resolve(name))
        return VStack(alignment: .leading, spacing: 8) {
            TransferFileLine(item: entry, detail: warning == nil ? formatBytes(file.bytes) : nil) {
                TextAction(L("Remove"), color: warning == nil ? .brand : .ember) {
                    file.releaseCopy()
                    items.removeAll { $0.id == file.id }
                    problem = nil
                    restriction = nil
                }
                .disabled(busy)
                .accessibilityLabel(Text(verbatim: L("Remove from selection") + ", " + name))
            }
            if let warning {
                Text(verbatim: warning).font(.subheadline.weight(.medium)).foregroundStyle(Color.ember)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 12)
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
                    failedImports.append(name(index, source) + " — " + error.userMessage)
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
            do {
                try await work()
                if submit, !Task.isCancelled, let receipt, receipt.added > 0, desk.currentPage == .upload(parent) {
                    desk.taskEnded(.uploadCreated)
                }
            } catch is CancellationError {
                if submit, !Task.isCancelled, drive.api.active { problem = L("Upload failed. Try again.") }
            } catch let limit as TransferRestriction {
                restriction = limit
                // Size and plan restrictions already have one explanation at the source.
                if limit == .space { problem = L("There is not enough cloud space.") }
                else if !needsPlus { problem = L("Upload limit reached.") }
            } catch { if !Task.isCancelled { problem = error.userMessage } }
        }
    }

    private func enqueue() async throws {
        guard !items.isEmpty else { return }
        guard Settings.value("uploadHost") != nil else { throw Issue("Cloud upload is currently unavailable.") }
        let selection = items.map { UploadSelection(url: $0.url, bytes: $0.bytes) }
        receipt = try await uploads.enqueue(selection, parent: target)
        // The queue owns its copies now. A rejected handoff leaves all staged files available to retry.
        for item in items { item.releaseCopy() }
        items.removeAll()
    }

    private func showDestination() {
        guard desk.currentPage == .upload(parent) else { return }
        desk.pop()
        desk.push(.cloud(target, destination))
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
