import SwiftUI

struct CreateShareScreen: View {
    let entry: Entry
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @State private var link: URL?
    @State private var limited = false
    @State private var problem: String?
    private var uncertain: Bool { entry.node.map { desk.unconfirmedShareNodes.contains($0) } ?? false }
    private var needsReview: Bool { uncertain || (limited && drive.member == false) }

    var body: some View {
        Column {
            PageHead(title: L("Create share link"))
            VStack(alignment: .leading, spacing: 16) {
                let fileLayout = type.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 12))
                fileLayout {
                    FileBadge(item: entry)
                    Text(verbatim: entry.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                }
                if let link {
                    Text(verbatim: link.absoluteString).font(.callout).privacySensitive()
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 12))
                    ShareLink(item: link) {
                        HStack {
                            Glyph(name: "ShareLink", size: 18)
                            Text(verbatim: L("Share link"))
                        }
                    }.buttonStyle(BillowButton(primary: true))
                    TextAction(L("Copy link")) {
                        UIPasteboard.general.string = link.absoluteString
                        desk.notice = L("Link copied.")
                    }.frame(maxWidth: .infinity)
                } else {
                    Text(verbatim: L("Anyone with this link can access the shared content."))
                        .foregroundStyle(Color.secondaryInk)
                    if drive.member == false {
                        Text(verbatim: L("Active link limit") + " · \(drive.quota.activeLinks)")
                            .font(.subheadline.weight(.medium)).foregroundStyle(limited ? Color.ember : Color.secondaryInk)
                        if limited {
                            Text(verbatim: L("Stop sharing an existing link or choose Plus to create another."))
                            TextAction(L("See Plus plans")) { desk.openPlans() }
                        }
                    }
                    if uncertain {
                        Text(verbatim: UnconfirmedShare().localizedDescription).foregroundStyle(Color.ember)
                    } else if let problem {
                        Text(verbatim: problem).foregroundStyle(Color.ember)
                    }
                    if needsReview {
                        Button(L("My shares"), action: openShares).buttonStyle(BillowButton(primary: true))
                    } else {
                        Button(L("Create share link"), action: createLink).buttonStyle(BillowButton(primary: true))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 18))
            if !needsReview {
                RuleButton(title: L("My shares"), action: openShares)
            }
        }
    }

    private func createLink() {
        guard !needsReview, link == nil else { return }
        desk.activity {
            limited = false
            problem = nil
            do { link = try await drive.createShare(entry) }
            catch TransferRestriction.sharing { limited = true }
            catch let error as UnconfirmedShare {
                if let node = entry.node { desk.unconfirmedShareNodes.insert(node) }
                else { problem = error.localizedDescription }
            } catch { problem = error.localizedDescription }
        }
    }

    private func openShares() {
        // A link can be revoked while its creation screen is underneath the list.
        link = nil
        limited = false
        problem = nil
        desk.push(.myShares)
    }
}

struct MySharesScreen: View {
    private enum RefreshStyle { case page, pull }
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @State private var rows: [ActiveShare] = []
    @State private var loading: RefreshStyle? = .page
    @State private var problem: String?
    @State private var generation = UUID()
    @State private var reload = 0

    var body: some View {
        Column {
            PageHead(title: L("My shares"), backRowAction: loading == nil && problem == nil ? L("Refresh") : nil) {
                reload += 1
            }
            if let problem {
                Problem(message: problem) { reload += 1 }
            } else {
                if loading == .page && !desk.busy {
                    ProgressMessage(line: L("Loading shared files…"))
                } else if !rows.isEmpty {
                    let limit = drive.member == false ? " / \(drive.quota.activeLinks)" : ""
                    SectionLine(title: L("My shares") + " · \(rows.count)" + limit)
                }
                if !rows.isEmpty {
                    // Preserve the list during refresh but never act on unchecked links.
                    LazyVStack(spacing: 12) {
                        ForEach(rows) { row in shareRow(row) }
                    }.disabled(loading != nil)
                } else if loading == nil {
                    EmptyShelf("ShareLink", title: L("No active links"), compact: true)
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
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: row.title).font(.headline).fixedSize(horizontal: false, vertical: true)
            if let code = row.code {
                Text(verbatim: code).font(.callout).foregroundStyle(Color.secondaryInk)
                    .privacySensitive().fixedSize(horizontal: false, vertical: true)
            }
            if let date = row.expires {
                let expires = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(appLocale))
                Text(verbatim: L("Expires") + " · " + expires)
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            }
            Hairline().padding(.top, 4)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { actions(row) }.fixedSize(horizontal: true, vertical: true)
                VStack(alignment: .leading, spacing: 4) { actions(row) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 6)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private func actions(_ row: ActiveShare) -> some View {
        if let url = Wire.url(row.code) {
            TextAction(L("Copy link")) {
                UIPasteboard.general.url = url
                desk.notice = L("Link copied.")
            }
        }
        TextAction(L("Stop sharing"), color: .ember) { confirm(row) }
    }

    private func refresh(_ style: RefreshStyle = .page) async {
        let id = UUID()
        let pendingReview = desk.unconfirmedShareNodes
        generation = id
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
