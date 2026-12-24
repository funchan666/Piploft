import MessageUI
import SwiftUI

struct AdReportPanel: View {
    let recipient: String
    let impression: AdImpression?
    @EnvironmentObject private var desk: Desk
    @Environment(\.openURL) private var openURL
    @State private var reason = "Not appropriate for my age"
    @State private var includeDetails = false
    @State private var composing = false
    @State private var delivery = Delivery.editing
    @State private var copied = false

    private enum Delivery { case editing, opening, external, unavailable, failed, sent }
    private let reasons = [
        "Not appropriate for my age", "Harmful or explicit content", "Spam or fraud", "Can’t close the ad", "Other",
    ]
    private var subject: String { Settings.displayName + " · " + L("Report an ad") }
    private func responseLabel(_ id: String) -> String {
        String(format: L("Ad response ID · %@"), locale: appLocale, id)
    }
    private var report: String {
        var lines = [L("Report an ad"), L(reason)]
        if includeDetails, let impression {
            lines += [L(impression.format.rawValue), impression.shownAt.ISO8601Format()]
            if let id = impression.responseID { lines.append(responseLabel(id)) }
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: L("Report an ad")).font(.title2.bold()).tracking(-0.45)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                TextAction(L("Close"), color: .secondaryInk) { desk.panel = nil }
            }
            if delivery == .sent {
                Text(verbatim: L("Report sent to Billow")).font(.headline).accessibilityAddTraits(.isHeader)
                Button(L("Done")) { desk.panel = nil }.buttonStyle(BillowButton(primary: true))
            } else {
                reasonsList
                if let impression { details(impression) }
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: L("Describe the ad in your email and review the report before sending."))
                        .foregroundStyle(Color.secondaryInk)
                    Text(verbatim: recipient).fontWeight(.semibold).textSelection(.enabled)
                }
                .font(.footnote).fixedSize(horizontal: false, vertical: true)
                actions
            }
        }
        .disabled(delivery == .opening)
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
                    if option != reasons.first { Hairline() }
                    Button {
                        reason = option
                    } label: {
                        HStack(spacing: 10) {
                            Text(verbatim: L(option)).font(.body).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if option == reason { Glyph(name: "Selected", size: 16).foregroundStyle(Color.brand) }
                        }
                        .multilineTextAlignment(.leading).padding(.vertical, 8)
                        .frame(minHeight: 46).contentShape(Rectangle())
                    }
                    .buttonStyle(BillowPress()).accessibilityAddTraits(reason == option ? .isSelected : [])
                }
            }
            .padding(.horizontal, 14).background(Color.insetSurface, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func details(_ ad: AdImpression) -> some View {
        Button {
            includeDetails.toggle()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(verbatim: L("Include details of the last ad")).font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    Text(verbatim: L(includeDetails ? "On" : "Off")).font(.subheadline.weight(.semibold))
                }.foregroundStyle(Color.brand)
                let time = ad.shownAt.formatted(.dateTime.month().day().hour().minute().locale(appLocale))
                Text(verbatim: L(ad.format.rawValue) + " · " + time)
                if includeDetails, let id = ad.responseID {
                    Text(verbatim: responseLabel(id)).privacySensitive()
                }
            }
            .font(.footnote).foregroundStyle(Color.secondaryInk).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).padding(14).contentShape(Rectangle())
            .background(Color.insetSurface, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(BillowPress()).accessibilityAddTraits(includeDetails ? .isSelected : [])
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if delivery == .unavailable {
                Text(verbatim: String(format: L("No email app is available. Copy the report and send it to %@."),
                                      locale: appLocale, recipient))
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
                Button(L(copied ? "Copied" : "Copy report")) {
                    UIPasteboard.general.string = [recipient, subject, report].joined(separator: "\n")
                    copied = true
                }.buttonStyle(BillowButton(primary: true))
            }
            Button(L(fallback ? "Open email app" : "Report by email"), action: email)
                .buttonStyle(BillowButton(primary: !fallback))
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
