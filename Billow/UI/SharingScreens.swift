import SwiftUI

struct CreateShareScreen: View {
    let entry: Entry
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var link: URL?
    @State private var copied: String?
    @State private var limited = false
    @State private var problem: String?
    private var uncertain: Bool { entry.node.map { desk.unconfirmedShareNodes.contains($0) } ?? false }
    private var needsReview: Bool { uncertain || (limited && drive.member == false) }

    var body: some View {
        let title = L(uncertain ? "Check share status" : link == nil ? "Create share link" : "Share link ready")
        Column(width: 552, spacing: 18, header: PageHead(title: title)) {
            if verticalSize != .compact && !type.isAccessibilitySize {
                BillowIllustration("LinkOrbit")
                    .frame(maxWidth: 104, maxHeight: 84)
                    .frame(maxWidth: .infinity).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 14) {
                file
                Hairline()
                if let link {
                    Text(verbatim: link.absoluteString).font(.callout).privacySensitive()
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    linkActions(link)
                } else {
                    creationDetails
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .billowFrost(radius: 20)
            if needsReview {
                Button(L("My shares"), action: openShares).buttonStyle(BillowButton(primary: uncertain))
            } else {
                if link == nil {
                    Button(L("Create share link"), action: createLink).buttonStyle(BillowButton(primary: true))
                        .disabled(desk.busy)
                }
                RuleButton(title: L("My shares"), glyph: "ShareLink", showsDivider: false, action: openShares)
            }
        }
        .onChange(of: link) { _, value in
            if value != nil { UIAccessibility.post(notification: .announcement, argument: L("Share link ready")) }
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
            if !uncertain {
                Text(verbatim: L(entry.kind == .folder ? "Anyone with this link can open this folder."
                                                       : "Anyone with this link can open this file."))
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: L("Check My shares for the expiration date after creating a link."))
                    .font(.footnote).foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
            }
            if !uncertain, drive.member == false {
                let count = drive.quota.activeLinks.formatted(.number.locale(appLocale))
                Text(verbatim: L("Active link limit") + " · " + count)
                    .font(.subheadline).monospacedDigit()
                    .foregroundStyle(limited ? Color.ember : Color.secondaryInk)
                if limited {
                    Text(verbatim: L("Stop sharing an existing link or choose Plus to create another."))
                        .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    Button(L("Upgrade to Plus")) { desk.openPlans() }.buttonStyle(BillowButton(primary: true))
                }
            }
            if uncertain {
                CloudWarning(message: UnconfirmedShare().localizedDescription)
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
        let copy = CopyShareLink(value: url.absoluteString, copied: $copied)
        return VStack(spacing: 10) { share; copy }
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
                else { problem = error.userMessage }
            } catch { problem = error.userMessage }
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
    @EnvironmentObject private var desk: Desk
    let value: String
    @Binding var copied: String?
    var isCode = false
    var title: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tap = 0

    var body: some View {
        let done = copied == value
        let label = L(isCode ? "Copy code" : "Copy link")
        let action = done ? L("Copied") : label
        Button {
            UIPasteboard.general.string = value
            copied = value
            tap += 1
            desk.notify(L(isCode ? "Code copied" : "Link copied."))
        } label: {
            // Keep both localized widths reserved, including when the status reverts.
            HStack(spacing: 8) {
                Glyph(name: done ? "Selected" : "FileStack", size: 16)
                ZStack {
                    Text(verbatim: label).opacity(done ? 0 : 1)
                    Text(verbatim: L("Copied")).foregroundStyle(Color.brand).opacity(done ? 1 : 0)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: done)
        }
        .buttonStyle(BillowButton(compact: title != nil))
        .accessibilityLabel(Text(verbatim: action + (title.map { ", " + $0 } ?? "")))
        .sensoryFeedback(.success, trigger: tap)
        .task(id: tap) {
            guard copied == value else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if copied == value { copied = nil }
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
    @State private var copied: String?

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
                               detail: L("Open a file’s menu in My drive and choose Create share link."),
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
        // The active-share list can contain a short code instead of a complete URL.
        let value = url?.absoluteString ?? row.code.flatMap { Links.code($0) == $0 ? $0 : nil }
        let copy = value.map { CopyShareLink(value: $0, copied: $copied, isCode: url == nil, title: row.title) }
        let metadata = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return VStack(alignment: .leading, spacing: 12) {
            metadata {
                FileBadge(item: row.item)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: row.title).font(.headline)
                        .lineLimit(type.isAccessibilitySize ? nil : 3).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if let size = row.item.size { Text(verbatim: formatBytes(size)).font(.caption).foregroundStyle(Color.secondaryInk) }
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
        Button(L("Stop sharing")) { confirm(row) }.buttonStyle(BillowButton(destructive: true, compact: true))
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
        } catch { if generation == id && !Task.isCancelled { problem = error.userMessage } }
    }
    private func confirm(_ row: ActiveShare) {
        desk.note(L("Stop sharing?"), [row.title, L("The link will stop working. Your files will stay in Billow.")]
            .compactMap { $0 }.joined(separator: "\n"), [
                Choice(L("Stop sharing"), destructive: true) {
                    desk.panel = nil
                    desk.activity {
                        do {
                            try await drive.stopSharing(row)
                            rows.removeAll { $0.id == row.id }
                            desk.notify(L("Sharing stopped"))
                        } catch { desk.notice = error.userMessage }
                        await refresh()
                    }
                }, desk.cancel
            ])
    }
}
