import SwiftUI
import UIKit

struct LinkInbox: View {
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var desk: Desk

    var body: some View {
        if !drive.journalReadable {
            Problem(message: L("Your link inbox could not be read.")) {
                do { try drive.loadIndexIfNeeded() } catch { desk.notice = error.localizedDescription }
            }
        } else if drive.index.inbox.isEmpty {
            EmptyShelf(
                "ShareLink", title: L("No links in your inbox"),
                detail: L("Keep shared links on this device, then choose which files to save."),
                actionTitle: L("Add a link")
            ) { desk.push(.addInboxLink) }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                let pins = drive.index.pinnedLinks
                SectionLine(title: L(pins.isEmpty ? "On this device" : "Pinned to Home"), action: L("Add a link")) {
                    desk.push(.addInboxLink)
                }
                LazyVStack(spacing: 0) {
                    ForEach(pins) { link in row(link) }
                    let others = drive.index.inbox.filter { $0.pinnedAt == nil }
                    if !pins.isEmpty && !others.isEmpty { SectionLine(title: L("Other links")).padding(.top, 12) }
                    ForEach(others) { link in row(link) }
                }
            }
        }
    }
    private func row(_ link: InboxLink) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    desk.push(.share(link.code, nil))
                } label: {
                    HStack(spacing: 12) {
                        Glyph(name: "ShareLink", size: 19).foregroundStyle(Color.brand)
                            .frame(width: 38, height: 38)
                            .background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: link.displayName).font(.body.weight(.medium)).lineLimit(2)
                            Text(verbatim: subtitle(link)).font(.caption).foregroundStyle(Color.secondaryInk)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                    }.padding(.vertical, 8).frame(minHeight: 60).contentShape(Rectangle())
                }.buttonStyle(BillowPress())
                IconAction(glyph: "More", label: L("More") + " · " + link.displayName) {
                    desk.note(link.displayName, link.displayName == link.code ? "" : link.code, [
                        Choice(L(link.pinnedAt == nil ? "Pin to Home" : "Unpin from Home")) {
                            desk.panel = nil
                            do { try drive.setInboxPin(link.code, pinned: link.pinnedAt == nil) }
                            catch { desk.notice = error.localizedDescription }
                        },
                        Choice(L("Edit label"), primary: true) { editLabel(link) },
                        Choice(L("Remove link"), destructive: true) { confirmRemoval(link) }, desk.cancel,
                    ])
                }
            }
            Hairline().padding(.leading, 50)
        }
    }
    private func subtitle(_ link: InboxLink) -> String {
        let date = link.added.formatted(Date.FormatStyle.dateTime.locale(appLocale).month(.abbreviated).day().year())
        return link.displayName == link.code ? date : link.code + " · " + date
    }
    private func editLabel(_ link: InboxLink) {
        desk.panel = .name(L("Edit label"), link.title ?? "", prompt: L("Label (optional)"), allowsEmpty: true) { value in
            desk.panel = nil
            do { try drive.editInboxLabel(link.code, label: value) } catch { desk.notice = error.localizedDescription }
        }
    }
    private func confirmRemoval(_ link: InboxLink) {
        desk.note(L("Remove link from this device?"), link.displayName, [
            Choice(L("Remove link"), destructive: true) {
                desk.panel = nil
                do { try drive.removeInboxLink(link.code) } catch { desk.notice = error.localizedDescription }
            }, desk.cancel,
        ])
    }
}

struct AddInboxLinkScreen: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @State private var input = ""
    @State private var label = ""
    @State private var problem: String?
    private enum Field: Hashable { case link, label }
    @FocusState private var focus: Field?

    var body: some View {
        Column(width: 520, spacing: 20, dismissKeyboard: { focus = nil }) {
            PageHead(title: L("Add a link"))
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(verbatim: L("Share link or short code")).font(.headline)
                    Spacer(minLength: 4)
                    TextAction(L("Paste")) {
                        guard let value = UIPasteboard.general.string, !value.isEmpty else {
                            problem = L("Copy a share link first.")
                            return
                        }
                        input = value
                        problem = nil
                    }
                }
                TextField("", text: $input, prompt: Text(verbatim: "\(Links.shareScheme)://open?link=…"))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .link).submitLabel(.next).onSubmit { focus = .label }
                    .fieldSurface(focused: focus == .link).accessibilityLabel(Text(verbatim: L("Share link or short code")))
                if let problem { Text(verbatim: problem).font(.subheadline).foregroundStyle(Color.ember) }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L("Label (optional)")).font(.headline)
                TextField("", text: $label).focused($focus, equals: .label).submitLabel(.done)
                    .onSubmit { submit() }.fieldSurface(focused: focus == .label)
                    .accessibilityLabel(Text(verbatim: L("Label (optional)")))
            }
            Button(L("Add to inbox")) { submit() }.buttonStyle(BillowButton(primary: true))
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.onAppear { focus = .link }
    }
    private func submit() {
        do {
            let added = try drive.keepLink(input, label: label)
            focus = nil
            desk.pop()
            if !added { desk.notice = L("This link is already in your inbox.") }
        } catch { problem = error.localizedDescription }
    }
}
