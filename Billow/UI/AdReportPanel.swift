import MessageUI
import SwiftUI

enum SupportTopic {
    case ad, share(String), feedback
    var title: String {
        switch self {
        case .ad: L("Report an ad")
        case .share: L("Report share")
        case .feedback: L("Help & feedback")
        }
    }
    var needsReason: Bool {
        switch self { case .ad, .share: true; default: false }
    }
    var explanation: String {
        switch self {
        case .ad: L("Describe the ad in your email and review the report before sending.")
        case .share(let code): L("This report includes the share code.") + " " + code
        case .feedback: L("Describe what happened. Do not include passwords or private links.")
        }
    }
}

struct AdReportPanel: View {
    let recipient: String
    let impression: AdImpression?
    let topic: SupportTopic
    @EnvironmentObject private var desk: Desk
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reason = "Not appropriate for my age"
    @State private var includeDetails = false
    @State private var composing = false
    @State private var delivery = Delivery.editing
    @State private var copied = false

    private enum Delivery { case editing, opening, external, unavailable, failed, sent }
    private var reasons: [String] {
        var list = ["Not appropriate for my age", "Harmful or explicit content", "Spam or fraud"]
        if case .ad = topic { list.append("Can’t close the ad") }
        else { list += ["Copyright violation", "Privacy violation"] }
        return list + ["Other"]
    }
    private var subject: String { Settings.displayName + " · " + topic.title }
    private func responseLabel(_ id: String) -> String {
        String(format: L("Ad response ID · %@"), locale: appLocale, id)
    }
    private var report: String {
        var lines = [topic.title, topic.explanation]
        if topic.needsReason { lines.append(L(reason)) }
        if includeDetails, let impression {
            lines += [L(impression.format.rawValue), impression.shownAt.ISO8601Format()]
            if let id = impression.responseID { lines.append(responseLabel(id)) }
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if delivery == .sent {
                HStack(spacing: 12) {
                    Glyph(name: "Selected", size: 24).foregroundStyle(Color.green)
                    Text(verbatim: topic.needsReason ? L("Report sent to Billow") : L("Email sent"))
                        .font(.title2.weight(.semibold)).tracking(-0.45)
                        .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                }
                .frame(maxWidth: .infinity)
                Button(L("Done")) { desk.panel = nil }.buttonStyle(BillowButton(primary: true))
            } else {
                let title = Text(verbatim: topic.title).font(.title2.weight(.semibold)).tracking(-0.45)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                let close = CloseControl() { desk.panel = nil }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        title.fixedSize()
                        Spacer(minLength: 0)
                        close.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 2) { close; title }
                }
                if topic.needsReason { reasonsList }
                if let impression { details(impression) }
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: topic.explanation).privacySensitive()
                        .foregroundStyle(Color.secondaryInk)
                }
                .font(.footnote).fixedSize(horizontal: false, vertical: true)
                actions
            }
        }
        .disabled(delivery == .opening)
        .sensoryFeedback(.selection, trigger: reason)
        .sensoryFeedback(.selection, trigger: includeDetails)
        .accessibilityAction(.escape) {
            if !composing && delivery != .opening { desk.panel = nil }
        }
        .onChange(of: report) { _, _ in
            copied = false
            delivery = .editing
        }
        .sheet(isPresented: $composing) {
            AdReportMail(recipient: recipient, subject: subject, report: report) { result in
                composing = false
                guard desk.drive.api.active, desk.reportingAd else { return }
                switch result {
                case .sent: delivery = .sent
                case .failed: delivery = .failed
                default: delivery = .editing
                }
            }
        }
    }

    private var reasonsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: L("Reason")).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(reasons, id: \.self) { option in
                    let selected = option == reason
                    if option != reasons.first { Hairline().padding(.horizontal, 12) }
                    Button {
                        reason = option
                    } label: {
                        HStack(spacing: 10) {
                            Text(verbatim: L(option)).font(.body).fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(selected ? Color.brand : Color.ink)
                            Spacer(minLength: 0)
                            Glyph(name: "Selected", size: 16).foregroundStyle(Color.brand)
                                .opacity(selected ? 1 : 0)
                        }
                        .multilineTextAlignment(.leading).padding(.vertical, 10).padding(.horizontal, 12)
                        .frame(minHeight: 46).background(selected ? Color.tintPaper : Color.clear)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selected)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(BillowPress()).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .background(Color.insetSurface).clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    private func details(_ ad: AdImpression) -> some View {
        Button {
            includeDetails.toggle()
        } label: {
            HStack(alignment: .top, spacing: 12) {
                CheckField(selected: includeDetails)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: L("Include details of the last ad")).font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.ink)
                    let time = ad.shownAt.formatted(.dateTime.month().day().hour().minute().locale(appLocale))
                    Text(verbatim: L(ad.format.rawValue) + " · " + time)
                    if includeDetails, let id = ad.responseID {
                        Text(verbatim: responseLabel(id)).privacySensitive()
                    }
                }
            }
            .font(.footnote).foregroundStyle(Color.secondaryInk).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(BillowPress()).accessibilityAddTraits(includeDetails ? .isSelected : [])
        .accessibilityValue(Text(verbatim: L(includeDetails ? "On" : "Off")))
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if delivery == .unavailable {
                Text(verbatim: L("No email app is available. Copy the report with the delivery address."))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            } else if delivery == .failed {
                Text(verbatim: L("The email couldn’t be sent. Try again or copy the report."))
                    .font(.footnote).foregroundStyle(Color.ember)
            } else if delivery == .external {
                Text(verbatim: L("Check your email app to finish sending the report."))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            }
            let fallback = delivery == .unavailable || delivery == .failed || delivery == .external
            if fallback {
                Button(L(copied ? "Copied" : topic.needsReason ? "Copy report" : "Copy message")) {
                    UIPasteboard.general.string = [recipient, subject, report].joined(separator: "\n")
                    copied = true
                }.buttonStyle(BillowButton(primary: true))
            }
            Button(L(fallback || !topic.needsReason ? "Open email app" : "Report by email"), action: email)
                .buttonStyle(BillowButton(primary: !fallback, isLoading: delivery == .opening))
        }
    }

    private func email() {
        guard !composing, delivery != .opening, desk.drive.api.active, desk.reportingAd else { return }
        copied = false
        if MFMailComposeViewController.canSendMail() {
            composing = true
            return
        }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = recipient
        components.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: report)]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { delivery = .unavailable; return }
        delivery = .opening
        openURL(url) { accepted in
            guard desk.drive.api.active, desk.reportingAd else { return }
            delivery = accepted ? .external : .unavailable
        }
    }
}

private struct AdReportMail: UIViewControllerRepresentable {
    let recipient: String
    let subject: String
    let report: String
    let finish: (MFMailComposeResult) -> Void

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MFMailComposeViewControllerDelegate {
        let finish: (MFMailComposeResult) -> Void
        init(_ finish: @escaping (MFMailComposeResult) -> Void) { self.finish = finish }

        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult, error: Error?) {
            finish(error == nil ? result : .failed)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let mail = MFMailComposeViewController()
        mail.mailComposeDelegate = context.coordinator
        mail.setToRecipients([recipient])
        mail.setSubject(subject)
        mail.setMessageBody(report, isHTML: false)
        return mail
    }
    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {}
}
