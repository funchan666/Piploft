import SwiftUI

struct CreateShareScreen: View {
    let entry: Entry
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var link: URL?
    @State private var copied: URL?
    @State private var limited = false
    @State private var problem: String?
    private var uncertain: Bool { entry.node.map { desk.unconfirmedShareNodes.contains($0) } ?? false }
    private var needsReview: Bool { uncertain || (limited && drive.member == false) }

    var body: some View {
        Column(width: 552, spacing: 18) {
            PageHead(title: L(link == nil ? "Create share link" : "Share link"))
            if verticalSize != .compact && !type.isAccessibilitySize {
                Image(decorative: "LinkOrbit").resizable().scaledToFit()
                    .frame(maxWidth: 180, maxHeight: 114)
                    .frame(maxWidth: .infinity).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 14) {
                file
                Hairline()
                if let link {
                    Text(verbatim: link.absoluteString).font(.callout).privacySensitive()
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else {
                    creationDetails
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .billowFrost(radius: 20)
            if let link {
                linkActions(link)
            } else if needsReview {
                Button(L("My shares"), action: openShares).buttonStyle(BillowButton(primary: true))
            } else {
                Button(L("Create share link"), action: createLink).buttonStyle(BillowButton(primary: true))
                    .disabled(desk.busy)
            }
            if !needsReview {
                RuleButton(title: L("My shares"), showsDivider: false, action: openShares)
            }
        }
        .onChange(of: link) { _, value in
            if value != nil { UIAccessibility.post(notification: .announcement, argument: L("Share link")) }
        }
    }

    private var file: some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            FileBadge(item: entry)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: entry.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: entry.displaySize).font(.footnote).foregroundStyle(Color.secondaryInk)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var creationDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: L("Anyone with this link can access the shared content."))
                .fixedSize(horizontal: false, vertical: true)
            if drive.member == false {
                let count = drive.quota.activeLinks.formatted(.number.locale(appLocale))
                Text(verbatim: L("Active link limit") + " · " + count)
                    .font(.subheadline).monospacedDigit()
                    .foregroundStyle(limited ? Color.ember : Color.secondaryInk)
                if limited {
                    Text(verbatim: L("Stop sharing an existing link or choose Plus to create another."))
                        .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    TextAction(L("See Plus plans")) { desk.openPlans() }
                }
            }
            if uncertain {
                Text(verbatim: UnconfirmedShare().localizedDescription).foregroundStyle(Color.ember)
            } else if let problem {
                Text(verbatim: problem).foregroundStyle(Color.ember)
            }
        }
    }

    private func linkActions(_ url: URL) -> some View {
        let share = ShareLink(item: url) {
            HStack(spacing: 10) {
                Glyph(name: "ShareLink", size: 18)
                Text(verbatim: L("Share link"))
            }
        }.buttonStyle(BillowButton(primary: true))
        let copy = CopyShareLink(url: url, copied: $copied)
        return ViewThatFits(in: .horizontal) {
            if !type.isAccessibilitySize {
                HStack(spacing: 12) { share; copy.fixedSize() }
            }
            VStack(spacing: 10) { share; copy }
        }
        .frame(maxWidth: .infinity)
        .transition(reduceMotion ? .identity : .opacity)
    }

    private func createLink() {
        guard !needsReview, link == nil else { return }
        desk.activity(message: L("Create share link")) {
            limited = false
            problem = nil
            do {
                let result = try await drive.createShare(entry)
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { link = result }
            } catch TransferRestriction.sharing { limited = true }
            catch let error as UnconfirmedShare {
                if let node = entry.node { desk.unconfirmedShareNodes.insert(node) }
                else { problem = error.localizedDescription }
            } catch { problem = error.localizedDescription }
        }
    }

    private func openShares() {
        // A link can be revoked while its creation screen is underneath the list.
        link = nil
        copied = nil
        limited = false
        problem = nil
        desk.push(.myShares)
    }
}

private struct CopyShareLink: View {
    let url: URL
    @Binding var copied: URL?
    var title: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tap = 0

    var body: some View {
        let done = copied == url
        let action = L(done ? "Copied" : "Copy link")
        Button {
            UIPasteboard.general.string = url.absoluteString
            copied = url
            tap += 1
            UIAccessibility.post(notification: .announcement, argument: L("Link copied."))
        } label: {
            // Keep both localized widths reserved, including when the status reverts.
            ZStack {
                Text(verbatim: L("Copy link")).opacity(done ? 0 : 1)
                Text(verbatim: L("Copied")).foregroundStyle(Color.brand).opacity(done ? 1 : 0)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: done)
        }
        .buttonStyle(BillowButton(compact: title != nil))
        .accessibilityLabel(Text(verbatim: action + (title.map { ", " + $0 } ?? "")))
        .sensoryFeedback(.success, trigger: tap)
        .task(id: tap) {
            guard copied == url else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if copied == url { copied = nil }
        }
    }
}

struct MySharesScreen: View {
    private enum RefreshStyle { case page, pull }
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @State private var rows: [ActiveShare] = []
    @State private var loading: RefreshStyle? = .page
    @State private var problem: String?
    @State private var generation = UUID()
    @State private var reload = 0
    @State private var copied: URL?

    private var title: String {
        guard !rows.isEmpty, problem == nil else { return L("My shares") }
        let count = rows.count.formatted(.number.locale(appLocale))
        let limit = drive.member == false ? " / " + drive.quota.activeLinks.formatted(.number.locale(appLocale)) : ""
        return L("My shares") + " · " + count + limit
    }

    var body: some View {
        Column(spacing: 12) {
            PageHead(title: title, backRowAction: loading == nil && problem == nil ? L("Refresh") : nil) {
                reload += 1
            }
            if let problem {
                Problem(message: problem) { reload += 1 }
            } else {
                if loading == .page && !desk.busy {
                    ProgressMessage(line: L("Loading shared files…"))
                }
                if !rows.isEmpty {
                    // Preserve the list during refresh but never act on unchecked links.
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in shareRow(row) }
                    }.disabled(loading != nil)
                } else if loading == nil {
                    EmptyShelf("ShareLink", title: L("No active links"),
                               actionTitle: L("Browse files"), artwork: "ShareEmpty") {
                        desk.push(.cloud(0, L("My drive")))
                    }
                }
            }
        }
        .task(id: reload) { await refresh() }
        .refreshable {
            guard loading == nil else { return }
            await refresh(.pull)
        }
    }

    private func shareRow(_ row: ActiveShare) -> some View {
        let url = Wire.url(row.code)
        let copy = url.map { CopyShareLink(url: $0, copied: $copied, title: row.title) }
        let metadata = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return VStack(alignment: .leading, spacing: 12) {
            metadata {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: row.title).font(.headline)
                        .lineLimit(type.isAccessibilitySize ? nil : 3).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if let code = row.code {
                        Text(verbatim: code).font(.subheadline).foregroundStyle(Color.secondaryInk)
                            .privacySensitive().textSelection(.enabled)
                            .lineLimit(url == nil || type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                    }
                    if let date = row.expires {
                        let expires = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(appLocale))
                        Text(verbatim: L("Expires") + " · " + expires)
                            .font(.footnote).monospacedDigit().foregroundStyle(Color.secondaryInk)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let url {
                    ShareLink(item: url) {
                        Glyph(name: "ShareLink", size: 19)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                            .controlGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous),
                                          interactive: true, tint: Color.brand.opacity(0.06))
                    }
                    .buttonStyle(BillowPress()).foregroundStyle(Color.brand)
                    .accessibilityLabel(Text(verbatim: L("Share link") + ", " + row.title))
                }
            }
            ViewThatFits(in: .horizontal) {
                if let copy {
                    HStack(spacing: 16) {
                        copy.fixedSize()
                        Spacer(minLength: 0)
                        revokeAction(row).fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    copy
                    revokeAction(row)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Hairline()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 14)
    }

    private func revokeAction(_ row: ActiveShare) -> some View {
        TextAction(L("Stop sharing"), color: .ember) { confirm(row) }
            .accessibilityLabel(Text(verbatim: L("Stop sharing") + ", " + row.title))
    }

    private func refresh(_ style: RefreshStyle = .page) async {
        let id = UUID()
        let pendingReview = desk.unconfirmedShareNodes
        generation = id
        copied = nil
        loading = style
        problem = nil
        defer { if generation == id { loading = nil } }
        do {
            let result = try await drive.activeShares()
            guard generation == id, !Task.isCancelled else { return }
            rows = result
            // Opening the page or starting a refresh alone does not let the user check the links.
            if desk.currentPage == .myShares, !pendingReview.isEmpty {
                desk.unconfirmedShareNodes.subtract(pendingReview)
            }
        } catch { if generation == id && !Task.isCancelled { problem = error.localizedDescription } }
    }
    private func confirm(_ row: ActiveShare) {
        desk.note(L("Stop sharing"), [row.title, row.code, L("The link will stop working. Your files will stay in Billow.")]
            .compactMap { $0 }.joined(separator: "\n"), [
                Choice(L("Stop sharing"), destructive: true) {
                    desk.panel = nil
                    desk.activity {
                        do {
                            try await drive.stopSharing(row)
                            rows.removeAll { $0.id == row.id }
                        } catch { desk.notice = error.localizedDescription }
                        await refresh()
                    }
                }, desk.cancel
            ])
    }
}
