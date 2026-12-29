import SwiftUI
import UIKit

private struct InboxHeading: View {
    let title: String
    let action: String
    var primary = false
    let perform: () -> Void

    var body: some View {
        let heading = Text(verbatim: title).font(.headline)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        let button = Button(action, action: perform).buttonStyle(BillowButton(primary: primary, compact: true))
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                heading.fixedSize()
                Spacer(minLength: 0)
                button.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) { heading; button }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LinkInbox: View {
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var desk: Desk
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pinFeedback = false

    var body: some View {
        if !drive.journalReadable {
            Problem(message: L("Your link inbox could not be read.")) {
                do { try drive.loadIndexIfNeeded() } catch { desk.notice = error.userMessage }
            }
        } else if drive.index.inbox.isEmpty {
            EmptyShelf(
                "ShareLink", title: L("No links in your inbox"),
                detail: L("Keep shared links on this device, then choose which files to save."),
                actionTitle: L("Add a link"), artwork: "InboxEmpty"
            ) { desk.push(.addInboxLink) }
        } else {
            let pins = drive.index.pinnedLinks
            let others = drive.index.inbox.filter { $0.pinnedAt == nil }
            VStack(alignment: .leading, spacing: 8) {
                let heading = L(pins.isEmpty ? "On this device" : "Pinned to Home")
                let count = pins.isEmpty ? others.count : pins.count
                InboxHeading(title: heading + " · " + count.formatted(.number.locale(appLocale)),
                             action: L("Add a link"), primary: true) { desk.push(.addInboxLink) }
                if !pins.isEmpty {
                    LazyVStack(spacing: 0) {
                        ForEach(pins) { link in row(link, divider: link.id != pins.last?.id) }
                    }
                    if !others.isEmpty {
                        SectionLine(title: L("Other links") + " · " + others.count.formatted(.number.locale(appLocale)))
                            .padding(.top, 12)
                    }
                }
                LazyVStack(spacing: 0) {
                    ForEach(others) { link in row(link, divider: link.id != others.last?.id) }
                }
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: pinFeedback)
            .sensoryFeedback(.selection, trigger: pinFeedback)
        }
    }

    private func row(_ link: InboxLink, divider: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { desk.push(.share(link.code, nil)) } label: {
                    HStack(spacing: 12) {
                        Glyph(name: "ShareLink", size: 19)
                            .foregroundStyle(link.pinnedAt == nil ? Color.secondaryInk : Color.brand)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: link.displayName).font(.body.weight(.medium))
                                .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                                .fixedSize(horizontal: false, vertical: true)
                            subtitle(link)
                            if drive.index.isBlocked(link.code) || drive.index.invalidShares?.contains(link.code) == true {
                                Text(verbatim: L(drive.index.isBlocked(link.code) ? "Share blocked" : "Unavailable"))
                                    .font(.caption.weight(.medium)).foregroundStyle(Color.ember)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                        .privacySensitive()
                    }.padding(.vertical, 10).frame(minHeight: 62).contentShape(Rectangle())
                }
                .buttonStyle(BillowPress())
                .accessibilityAction(named: Text(verbatim: pinTitle(link))) { changePin(link) }
                .accessibilityAction(named: Text(verbatim: L("Edit label"))) { editLabel(link) }
                IconAction(glyph: "More", label: L("More") + " · " + link.displayName) {
                    desk.note(link.displayName, link.displayName == link.code ? "" : link.code, [
                        Choice(pinTitle(link), glyph: "FavoriteMark") {
                            desk.panel = nil
                            changePin(link)
                        },
                        Choice(L("Edit label"), glyph: "Document") { editLabel(link) },
                        Choice(L("Remove link"), destructive: true, glyph: "CleanShelf") { confirmRemoval(link) }, desk.cancel,
                    ])
                }
            }
            if divider { Hairline().padding(.leading, 31) }
        }
    }

    private func subtitle(_ link: InboxLink) -> some View {
        let date = link.added.formatted(Date.FormatStyle.dateTime.locale(appLocale).month(.abbreviated).day().year())
        let added = Text(verbatim: date)
        return Group {
            if link.displayName != link.code {
                let code = Text(verbatim: link.code)
                    .lineLimit(type.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { code.fixedSize(); Text(verbatim: "·"); added.fixedSize() }
                    VStack(alignment: .leading, spacing: 3) { code; added }
                }
            } else {
                added
            }
        }
        .font(.caption).foregroundStyle(Color.secondaryInk)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func pinTitle(_ link: InboxLink) -> String {
        L(link.pinnedAt == nil ? "Pin to Home" : "Unpin from Home")
    }

    private func changePin(_ link: InboxLink) {
        do {
            try drive.setInboxPin(link.code, pinned: link.pinnedAt == nil)
            pinFeedback.toggle()
        } catch { desk.notice = error.userMessage }
    }

    private func editLabel(_ link: InboxLink) {
        desk.panel = .name(L("Edit label"), link.title ?? "", prompt: L("Label (optional)"), allowsEmpty: true) { value in
            do {
                try drive.editInboxLabel(link.code, label: value)
                desk.panel = nil
            } catch { desk.notice = error.userMessage }
        }
    }

    private func confirmRemoval(_ link: InboxLink) {
        desk.note(L("Remove link from this device?"), link.displayName + "\n" + L("The original link and your saved files are unchanged."), [
            Choice(L("Remove link"), destructive: true) {
                desk.panel = nil
                do { try drive.removeInboxLink(link.code) } catch { desk.notice = error.userMessage }
            }, desk.cancel,
        ])
    }
}

struct AddInboxLinkScreen: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var type
    @State private var input = ""
    @State private var label = ""
    @State private var problem: String?
    private enum Field: Hashable { case link, label }
    @FocusState private var focus: Field?
    private var empty: Bool { input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Column(width: 520, spacing: 20, dismissKeyboard: { focus = nil }) {
            PageHead(title: L("Add a link"))
            VStack(alignment: .leading, spacing: 8) {
                InboxHeading(title: L("Share link or short code"), action: L("Paste"), perform: paste)
                linkField
                if let problem {
                    Text(verbatim: problem).font(.subheadline).foregroundStyle(Color.ember)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let code = Links.code(input, forInbox: true), drive.index.inbox.contains(where: { $0.code == code }) {
                    Text(verbatim: L("This link is already in your inbox."))
                        .font(.subheadline).foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L("Label (optional)")).font(.headline)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                TextField("", text: $label).focused($focus, equals: .label).submitLabel(.done)
                    .onSubmit { submit() }.frame(minHeight: 44).fieldSurface(focused: focus == .label)
                    .accessibilityLabel(Text(verbatim: L("Label (optional)")))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focus == .label)
            }
            Text(verbatim: L("Links stay on this device. You can save files to your drive later.")).font(.footnote).foregroundStyle(Color.secondaryInk)
            Button(L("Add to inbox"), action: submit).buttonStyle(BillowButton(primary: true)).disabled(empty)
        }
        .onAppear { focus = .link }
        .onChange(of: problem) { _, message in
            if let message { UIAccessibility.post(notification: .announcement, argument: message) }
        }
    }

    private var linkField: some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 10))
        let text = Binding(get: { input }, set: { value in
            input = value
            problem = nil
        })
        return layout {
            HStack(spacing: 10) {
                Glyph(name: "ShareLink", size: 18)
                    .foregroundStyle(problem != nil ? Color.ember : (focus == .link ? Color.brand : Color.secondaryInk))
                TextField("", text: text, prompt: Text(verbatim: L("Paste an HTTPS link or short code")))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .link).submitLabel(.next)
                    .onSubmit { advance() }.frame(minHeight: 44).privacySensitive()
                    .accessibilityLabel(Text(verbatim: L("Share link or short code")))
            }
            if !input.isEmpty {
                TextAction(L("Clear")) {
                    input = ""
                    problem = nil
                    focus = .link
                }
                .layoutPriority(1)
                .accessibilityLabel(Text(verbatim: L("Clear") + ", " + L("Share link or short code")))
            }
        }
        .fieldSurface(focused: focus == .link)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focus == .link)
    }

    private func paste() {
        guard let value = UIPasteboard.general.string,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            problem = L("Copy a share link first.")
            focus = .link
            return
        }
        input = value.trimmingCharacters(in: .whitespacesAndNewlines)
        advance()
    }

    private func advance() {
        guard Links.code(input, forInbox: true) != nil else {
            problem = L("Enter a share link or short code.")
            focus = .link
            return
        }
        problem = nil
        focus = .label
    }

    private func submit() {
        guard desk.currentPage == .addInboxLink else { return }
        do {
            let added = try drive.keepLink(input, label: label)
            focus = nil
            desk.pop()
            if !added { desk.notice = L("This link is already in your inbox.") }
            else if desk.tab == .home { desk.notice = L("Link inbox") + " · " + L("Saved") }
        } catch {
            problem = error.userMessage
            focus = .link
        }
    }
}
