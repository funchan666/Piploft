import SwiftUI

struct CreateShareScreen: View {
    let entry: Entry
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @State private var link: URL?
    @State private var limited = false
    @State private var uncertain = false
    @State private var problem: String?

    var body: some View {
        Column {
            PageHead(title: L("Create share link"))
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    FileBadge(item: entry)
                    Text(verbatim: entry.name).font(.headline)
                }
                if let link {
                    Text(verbatim: link.absoluteString).font(.callout).privacySensitive()
                    ShareLink(item: link) {
                        HStack {
                            Glyph(name: "ShareLink", size: 18)
                            Text(verbatim: L("Share link"))
                        }
                    }.buttonStyle(BillowButton(primary: true))
                    TextAction(L("Copy link")) {
                        UIPasteboard.general.string = link.absoluteString
                        desk.notice = L("Link copied.")
                    }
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
                    if let problem { Text(verbatim: problem).foregroundStyle(Color.ember) }
                    Button(L("Create share link")) {
                        desk.activity {
                            limited = false
                            problem = nil
                            do { link = try await drive.createShare(entry) }
                            catch TransferRestriction.sharing { limited = true }
                            catch let error as UnconfirmedShare {
                                uncertain = true
                                problem = error.localizedDescription
                            } catch { problem = error.localizedDescription }
                        }
                    }.buttonStyle(BillowButton(primary: true))
                        .disabled(uncertain || (limited && drive.member == false))
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 18))
            RuleButton(title: L("My shares")) {
                // A link can be revoked while its creation screen is underneath the list.
                link = nil
                uncertain = false
                limited = false
                problem = nil
                desk.push(.myShares)
            }
        }
    }
}

struct MySharesScreen: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @State private var rows: [ActiveShare] = []
    @State private var loading = true
    @State private var problem: String?
    @State private var generation = UUID()

    var body: some View {
        Column {
            PageHead(title: L("My shares"), backRowAction: L("Refresh")) { Task { await refresh() } }
            if loading { ProgressMessage(line: L("Loading shared files…")) }
            else if let problem { Problem(message: problem) { Task { await refresh() } } }
            else if rows.isEmpty { EmptyShelf("ShareLink", title: L("No active links"), compact: true) }
            else {
                let limit = drive.member == false ? " / \(drive.quota.activeLinks)" : ""
                SectionLine(title: L("My shares") + " · \(rows.count)" + limit)
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: row.title).font(.headline)
                        if let code = row.code {
                            Text(verbatim: code).font(.callout).foregroundStyle(Color.secondaryInk).privacySensitive()
                        }
                        if let date = row.expires {
                            Text(verbatim: L("Expires") + " · " + date.formatted(date: .abbreviated, time: .shortened))
                                .font(.footnote).foregroundStyle(Color.secondaryInk)
                        }
                        if let url = Wire.url(row.code) {
                            TextAction(L("Copy link")) {
                                UIPasteboard.general.url = url
                                desk.notice = L("Link copied.")
                            }
                        }
                        TextAction(L("Stop sharing"), color: .ember) { confirm(row) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }.task { await refresh() }.refreshable { await refresh() }
    }
    private func refresh() async {
        let id = UUID()
        generation = id
        loading = true
        problem = nil
        defer { if generation == id { loading = false } }
        do {
            let result = try await drive.activeShares()
            if generation == id { rows = result }
        } catch { if generation == id && !Task.isCancelled { problem = error.localizedDescription } }
    }
    private func confirm(_ row: ActiveShare) {
        desk.note(L("Stop sharing"), [row.title, row.code, L("The link will stop working. Your files will stay in Billow.")]
            .compactMap { $0 }.joined(separator: "\n"), [
                Choice(L("Stop sharing"), destructive: true) {
                    desk.panel = nil
                    desk.activity {
                        do { try await drive.stopSharing(row) }
                        catch { desk.notice = error.localizedDescription }
                        await refresh()
                    }
                }, desk.cancel
            ])
    }
}
