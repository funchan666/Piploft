import SwiftUI

struct PanelHost: View {
    let panel: Panel
    @EnvironmentObject private var ads: Advertising
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var shop: Subscriptions
    @EnvironmentObject private var desk: Desk
    @FocusState private var editingName: Bool
    private var dismissKeyboard: (() -> Void)? {
        guard case .name = panel else { return nil }
        return { editingName = false }
    }
    var body: some View {
        ZStack {
            switch panel {
            case .welcome: WelcomeScreen()
            case .web(let title, let url, let privacyPolicy, let back):
                WebPage(title: title, url: url, back: back)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if privacyPolicy && ads.optionsRequired {
                            TextAction(L("Ad privacy choices")) { desk.activity { try await ads.privacy() } }
                                .frame(maxWidth: .infinity).background(Color.surface)
                        }
                    }
            default:
                Color.black.opacity(0.28).ignoresSafeArea().accessibilityHidden(true)
                if let dismissKeyboard { KeyboardBackdrop(dismiss: dismissKeyboard).ignoresSafeArea() }
                GeometryReader { proxy in
                    DialogPlacement(blocks: Self.blocks(proxy)) {
                        FittingPanel(dismissKeyboard: dismissKeyboard) { contents }
                    }
                }
            }
        }.foregroundStyle(Color.ink)
    }
    static func blocks(_ g: GeometryProxy) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return (g.reservedRegions(kind: .occlusion) + g.reservedRegions(kind: .division)).filter(\.isActive).map(
            \.frame)
    }
    @ViewBuilder private var contents: some View {
        switch panel {
        case .note(let note), .adGuide(let note):
            let showReward = note.rewardBytes == drive.quota.reward && !shop.busy && !shop.suppressesAds && ads.mayReward
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: note.title).font(.title2.weight(.bold)).tracking(-0.5).accessibilityAddTraits(
                        .isHeader)
                    if !note.detail.isEmpty {
                        Text(verbatim: note.detail).font(.subheadline).foregroundStyle(Color.secondaryInk)
                    }
                    if showReward, let bytes = note.rewardBytes {
                        Text(verbatim: Quota.rewardText(bytes: bytes)).font(.subheadline.weight(.semibold))
                    }
                }
                let choices = note.actions.filter { $0.rewardBytes == nil || showReward }
                VStack(spacing: 0) {
                    ForEach(choices) { action in
                        if action.primary {
                            Button(role: action.destructive ? .destructive : nil, action: action.run) {
                                Text(verbatim: action.title)
                            }
                            .buttonStyle(BillowButton(primary: true, destructive: action.destructive))
                            .padding(.vertical, 5)
                        } else {
                            Button(role: action.destructive ? .destructive : nil, action: action.run) {
                                Text(verbatim: action.title)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(action.destructive ? Color.ember : .brand)
                                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                                    .padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 50)
                                    .contentShape(Rectangle())
                            }.buttonStyle(BillowPress())
                            if action.id != choices.last?.id { Hairline() }
                        }
                    }
                }
            }
        case .name(let title, let value, let prompt, let allowsEmpty, let action):
            NamePanel(title: title, original: value, prompt: prompt ?? L("Folder or file name"), allowsEmpty: allowsEmpty,
                focus: $editingName, action: action)
        case .destination(let req): DestinationPanel(request: req)
        case .language: LanguagePanel()
        case .reportAd(let recipient, let impression):
            AdReportPanel(recipient: recipient, impression: impression)
        case .web, .welcome: EmptyView()
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct FittingPanel<Content: View>: View {
    let content: Content
    let dismissKeyboard: (() -> Void)?
    @State private var contentHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    init(dismissKeyboard: (() -> Void)?, @ViewBuilder content: () -> Content) {
        self.dismissKeyboard = dismissKeyboard
        self.content = content()
    }
    var body: some View {
        ScrollView {
            content.padding(.horizontal, 22).padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { if let dismissKeyboard { KeyboardBackdrop(dismiss: dismissKeyboard) } }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: ContentHeightKey.self, value: geometry.size.height)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }.scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
            .frame(maxHeight: contentHeight)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .billowFrost(radius: 26)
            .shadow(color: .black.opacity(0.09), radius: 22, y: 10)
            .opacity(contentHeight == nil ? 0 : 1)
            .scaleEffect(contentHeight == nil && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: contentHeight != nil)
            .onPreferenceChange(ContentHeightKey.self) { height in
                if height > 0, contentHeight != height.rounded(.up) { contentHeight = height.rounded(.up) }
            }
    }
}

private struct WelcomeScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var type
    @State private var benefits = false

    var body: some View {
        GeometryReader { geometry in
            let margins = geometry.billowContentMargins
            let compact = type.isAccessibilitySize || geometry.size.height < 578
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 12) {
                            if benefits {
                                BackAction { benefits = false }
                            } else {
                                Text(verbatim: "Billow").font(.system(.title2, design: .serif, weight: .semibold))
                            }
                            Spacer()
                            Text(verbatim: benefits ? "2 / 2" : "1 / 2")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(Color.secondaryInk)
                        }
                        .frame(minHeight: 44).protectedBar(atTop: true).id("welcome-top")

                        Image(decorative: benefits ? "PlusCrown" : "DriveHarbor")
                            .resizable().scaledToFit().frame(maxWidth: 310, maxHeight: compact ? 94 : 186)
                            .frame(maxWidth: .infinity)
                            .id(benefits)
                            .transition(.opacity)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: benefits)
                        Text(verbatim: L(benefits ? "Billow Plus" : "Welcome to Billow"))
                            .font(.system(.largeTitle, design: .serif, weight: .semibold))
                            .tracking(-0.8).fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        if benefits {
                            VStack(alignment: .leading, spacing: 12) {
                                benefit("BillowDrive", String(format: L("%@ of cloud storage"), locale: appLocale,
                                                              formatBytes(10_000_000_000_000)))
                                benefit("Transfer", L("Faster transfers with Plus"))
                                benefit("ShareLink", L("Preview shared files before saving"))
                            }
                        }
                        Text(verbatim: L(benefits ? "Browse without ads and save eligible videos to Photos."
                                                 : "Save shared files, organize them in folders, and resume your videos."))
                            .font(.body).foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        VStack(spacing: 10) {
                            if benefits {
                                choice(L("View paid plans"), detail: L("Billow Plus"), primary: true) {
                                    desk.finishWelcome(viewPlans: true)
                                }
                            } else {
                                choice(L("Next"), detail: L("Billow Plus"), primary: true) { benefits = true }
                            }
                            choice(L("Use for free"), detail: drive.quota.base.map {
                                String(format: L("%@ of cloud storage"), locale: appLocale, formatBytes($0))
                            } ?? L("Save and organize files."), primary: false) { desk.finishWelcome(viewPlans: false) }
                        }.protectedBar()
                    }
                    .frame(maxWidth: 500, minHeight: max(0, geometry.size.height - 36), alignment: .topLeading)
                    .padding(.top, 10).padding(.bottom, 26)
                    .padding(.leading, max(22, margins.leading)).padding(.trailing, max(22, margins.trailing))
                    .frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
                .onChange(of: benefits) { _, next in
                    scroll.scrollTo("welcome-top", anchor: .top)
                    UIAccessibility.post(notification: .screenChanged, argument: L(next ? "Billow Plus" : "Welcome to Billow"))
                }
            }
        }
        .foregroundStyle(Color.ink)
        .background { BillowBackdrop(intensity: 0.065) }
    }

    private func benefit(_ art: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Glyph(name: art, size: 20).foregroundStyle(Color.brand)
            Text(verbatim: text).font(.headline).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choice(_ title: String, detail: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.headline)
                    Text(verbatim: detail).font(.subheadline)
                        .foregroundStyle(primary ? Color.actionLabel : .secondaryInk)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Glyph(name: "Back", size: 12, forward: true)
            }
            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
        }.buttonStyle(BillowButton(primary: primary))
    }
}
private struct DialogPlacement: Layout {
    let blocks: [CGRect]
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let frame = CGRect(origin: .zero, size: bounds.size).insetBy(dx: 16, dy: 12)
        func fit(_ area: CGRect) -> CGRect {
            let width = min(460, max(1, area.width))
            let available = max(1, area.height)
            let size = child.sizeThatFits(ProposedViewSize(width: width, height: available))
            let height = min(available, size.height)
            return CGRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
        }
        var areas = [frame]
        for block in blocks {
            areas = areas.flatMap { area -> [CGRect] in
                let hit = area.intersection(block)
                guard !hit.isNull, fit(area).intersects(hit) else { return [area] }
                return [
                    CGRect(x: area.minX, y: area.minY, width: hit.minX - area.minX, height: area.height),
                    CGRect(x: hit.maxX, y: area.minY, width: area.maxX - hit.maxX, height: area.height),
                    CGRect(x: area.minX, y: area.minY, width: area.width, height: hit.minY - area.minY),
                    CGRect(x: area.minX, y: hit.maxY, width: area.width, height: area.maxY - hit.maxY),
                ].filter { $0.width > 0 && $0.height > 0 }
            }
        }
        let target = areas.map(fit).max { $0.width * $0.height < $1.width * $1.height } ?? fit(frame)
        child.place(
            at: CGPoint(x: bounds.minX + target.minX, y: bounds.minY + target.minY), anchor: .topLeading,
            proposal: ProposedViewSize(target.size))
    }
}
enum AccountPolicy: String, Identifiable, CaseIterable {
    case terms, privacy
    var id: Self { self }
    var title: String { self == .terms ? L("Terms of use") : L("Privacy policy") }
    var url: URL? { Wire.url(Settings.value(rawValue)) }
}

struct WebPage: View {
    let title: String
    let url: URL?
    let back: () -> Void
    @State private var problem: String?
    @State private var loading = true
    @State private var displayedURL: URL?
    @State private var attempt = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(verbatim: (displayedURL ?? url)?.host ?? title)
                    .font(.subheadline.weight(.medium)).foregroundStyle(Color.secondaryInk)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if url != nil && loading {
                    HStack { LoadingGlyph(size: 18) }.accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: L("Loading…")))
                }
                TextAction(L("Close"), back)
            }.padding(.horizontal, 20).protectedBar(atTop: true)
            Hairline()
            if let problem {
                Problem(message: problem) {
                    self.problem = nil
                    attempt += 1
                }.padding(.horizontal, 20)
            }
            if let url {
                PolicyReader(url: url, problem: $problem, loading: $loading, displayedURL: $displayedURL, attempt: attempt)
            } else {
                Column(width: 580, canvas: .surface) {
                    Text(verbatim: L("This document is a placeholder in the test build."))
                        .font(.body).foregroundStyle(Color.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .foregroundStyle(Color.ink).background(Color.surface.ignoresSafeArea())
            .accessibilityAction(.escape, back)
    }
}
private struct PanelHeading: View {
    let title: String
    let action: String
    @EnvironmentObject private var desk: Desk

    var body: some View {
        let heading = Text(verbatim: title).font(.title2.weight(.semibold)).tracking(-0.45)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        let close = TextAction(action) { desk.panel = nil }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                heading.fixedSize()
                Spacer(minLength: 0)
                close.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                close.frame(maxWidth: .infinity, alignment: .trailing)
                heading
            }
        }
    }
}

struct NamePanel: View {
    let title: String
    let prompt: String
    let allowsEmpty: Bool
    let action: (String) -> Void
    @EnvironmentObject var desk: Desk
    @State private var name: String
    @FocusState.Binding var focus: Bool
    init(title: String, original: String, prompt: String, allowsEmpty: Bool, focus: FocusState<Bool>.Binding,
         action: @escaping (String) -> Void) {
        self.title = title
        self.prompt = prompt
        self.allowsEmpty = allowsEmpty
        self._focus = focus
        self.action = action
        _name = State(initialValue: original)
    }
    var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeading(title: title, action: L("Cancel"))
            TextField("", text: $name, prompt: Text(verbatim: prompt))
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .focused($focus).fieldSurface(focused: focus)
                .accessibilityLabel(Text(verbatim: title))
                .submitLabel(.done).onSubmit { commit() }
            Button(L("Save")) { commit() }.buttonStyle(BillowButton(primary: true)).disabled(!allowsEmpty && trimmed.isEmpty)
        }
        .onAppear { focus = true }
        .accessibilityAction(.escape) { desk.panel = nil }
    }
    func commit() {
        guard allowsEmpty || !trimmed.isEmpty else { return }
        focus = false
        action(trimmed)
    }
}
struct DestinationPanel: View {
    let request: FolderPickerRequest
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @State private var parent: Int64
    @State private var nodes: [Entry] = []
    @State private var parentOf: [Int64: Int64] = [:]
    @State private var labels: [Int64: String] = [:]
    @State private var loading = true
    @State private var problem: String?
    @State private var retry = 0
    init(request: FolderPickerRequest) {
        self.request = request
        _parent = State(initialValue: request.initial)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeading(title: request.title, action: L("Cancel"))
            currentFolder
            if loading { ProgressMessage(line: L("Loading folders…")) }
            if let problem { Problem(message: problem) { retry += 1 } }
            if !loading && problem == nil && nodes.isEmpty {
                EmptyShelf("FileStack", title: L("No available subfolders"), compact: true, artwork: "FilesEmpty")
            }
            Button(L("Choose this folder")) { request.choose(parent) }
                .buttonStyle(BillowButton(primary: true)).disabled(loading || problem != nil)
            VStack(spacing: 0) {
                ForEach(nodes) { node in
                    RuleButton(title: node.name, glyph: "Folder", showsDivider: node.id != nodes.last?.id) {
                        guard let id = node.node else { return }
                        parentOf[id] = parent
                        labels[id] = node.name
                        enter(id)
                    }
                }
            }
        }.task(id: "\(parent):\(retry)") {
            loading = true
            nodes = []
            problem = nil
            do {
                let requested = parent
                let rows = try await drive.reader.tree(parent: requested)
                try Task.checkCancellation()
                guard requested == parent else { return }
                nodes = rows.filter { e in
                    guard e.kind == .folder, let id = e.node else { return false }
                    if let cap = drive.capacity, let inv = drive.inventory {
                        return (try? inv.locked(id, limit: cap)) == false
                    }
                    return true
                }
                loading = false
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                loading = false
            }
        }
        .accessibilityAction(.escape) { desk.panel = nil }
    }

    private var currentFolder: some View {
        let title = parent == 0 ? L("My drive") : labels[parent] ?? drive.inventory?.nodes[parent]?.name ?? L("Folder")
        let name = HStack(spacing: 10) {
            Glyph(name: "Folder", size: 19).foregroundStyle(Color.brand)
            Text(verbatim: title).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
        }
        let up = TextAction(L("Up one level")) {
            enter(parentOf[parent] ?? drive.inventory?.nodes[parent]?.parent ?? 0)
        }
        return Group {
            if parent == 0 {
                name
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { name.fixedSize(); Spacer(minLength: 0); up.fixedSize() }
                    VStack(alignment: .leading, spacing: 4) { name; up }
                }
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func enter(_ folder: Int64) {
        guard folder != parent else { return }
        loading = true
        nodes = []
        problem = nil
        parent = folder
    }
}
struct LanguagePanel: View {
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultCode
    @EnvironmentObject var desk: Desk
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeading(title: L("Language"), action: L("Close")).padding(.bottom, 10)
            ForEach([""] + AppLanguage.supported, id: \.self) { code in
                Button {
                    language = code
                    desk.panel = nil
                } label: {
                    HStack(spacing: 8) {
                        let native = Locale(identifier: code).localizedString(forIdentifier: code) ?? code
                        let local = appLocale.localizedString(forIdentifier: code) ?? code
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: code.isEmpty ? L("System language") : native)
                                .font(.body.weight(language == code ? .semibold : .regular))
                            if !code.isEmpty && native != local {
                                Text(verbatim: local).font(.footnote).foregroundStyle(Color.secondaryInk)
                            }
                        }.padding(.vertical, 8).multilineTextAlignment(.leading)
                        Spacer()
                        if language == code { Glyph(name: "Selected", size: 16).foregroundStyle(Color.brand) }
                    }
                    .padding(.horizontal, 12).frame(minHeight: 54)
                    .background(language == code ? Color.tintPaper : .clear, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
                }.buttonStyle(BillowPress()).accessibilityAddTraits(language == code ? .isSelected : [])
            }
        }
        .accessibilityAction(.escape) { desk.panel = nil }
    }
}
