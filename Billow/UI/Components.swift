import SwiftUI
import ImageIO
import QuickLookThumbnailing

extension Color {
    static let paper = Color("Paper"), surface = Color("Surface"), ink = Color("Ink")
    static let secondaryInk = Color("SecondaryInk"), brand = Color("Accent")
    static let actionFill = Color("Action"), actionLabel = Color("OnAction")
    static let tintPaper = Color("TintPaper"), hairline = Color("Rule"), ember = Color("Ember")
    static let insetSurface = Color("Inset"), feature = Color("Feature"), dangerFill = Color("DangerFill")
    static let fileVideo = Color("VideoInk"), videoTint = Color("VideoTint")
    static let filePDF = Color("PDFInk"), pdfTint = Color("PDFTint")
}

extension Drive {
    var availableSpaceLabel: String {
        remaining.map(formatBytes) ?? L(readingInventory ? "Checking space" : "Size unavailable")
    }
}

struct Hairline: View {
    @Environment(\.displayScale) private var scale
    var body: some View { Rectangle().fill(Color.hairline).frame(height: 1 / max(scale, 1)).accessibilityHidden(true) }
}

private struct PressFeedback: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion ? 0.982 : 1)
            .opacity(pressed ? 0.76 : 1)
            .animation(reduceMotion ? nil : (pressed ? .easeOut(duration: 0.07) : .smooth(duration: 0.2)), value: pressed)
    }
}

struct BillowPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(PressFeedback(pressed: configuration.isPressed))
    }
}

struct BillowButton: ButtonStyle {
    var primary = false
    var destructive = false
    var isLoading = false
    @Environment(\.isEnabled) private var enabled
    init(primary: Bool = false, destructive: Bool = false, isLoading: Bool = false) {
        self.primary = primary
        self.destructive = destructive
        self.isLoading = isLoading
    }
    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = primary ? (destructive ? .dangerFill : .actionFill) : .surface
        let label: Color = primary ? .actionLabel : (destructive ? .ember : .ink)
        let face = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return HStack(spacing: 10) {
            if isLoading { LoadingGlyph(color: label) }
            configuration.label
        }
        .font(.body.weight(.semibold)).multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16).padding(.vertical, 13).frame(maxWidth: .infinity, minHeight: 52)
        .foregroundStyle(enabled || isLoading ? label : .secondaryInk)
        .background(enabled || isLoading ? fill : .insetSurface, in: face)
        .overlay { if !primary { face.strokeBorder(Color.hairline).allowsHitTesting(false) } }
        .contentShape(face)
        .modifier(PressFeedback(pressed: configuration.isPressed && !isLoading))
    }
}

struct TextAction: View {
    let title: String
    var color: Color = .brand
    let perform: () -> Void
    @Environment(\.isEnabled) private var enabled
    init(_ title: String, color: Color = .brand, _ action: @escaping () -> Void) {
        self.title = title
        self.color = color
        perform = action
    }
    var body: some View {
        Button(action: perform) {
            Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(enabled ? color : .secondaryInk)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(BillowPress())
    }
}

struct Glyph: View {
    let name: String
    var size: CGFloat = 20
    var forward = false
    var body: some View {
        Image(name).renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size)
            .scaleEffect(x: forward ? -1 : 1, y: 1)
            .flipsForRightToLeftLayoutDirection(name == "Back").accessibilityHidden(true)
    }
}

struct IconAction: View {
    let glyph: String
    let label: String
    var color: Color = .ink
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Glyph(name: glyph, size: glyph == "More" ? 21 : 18).foregroundStyle(color)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: label))
    }
}

struct SectionLine: View {
    let title: String
    var action: String? = nil
    var run: (() -> Void)? = nil
    var body: some View {
        let heading = Text(verbatim: title).font(.headline.weight(.semibold)).tracking(-0.3)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        if let action, let run {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    TextAction(action, run).fixedSize()
                }
                VStack(alignment: .leading, spacing: 0) {
                    heading
                    TextAction(action, run)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            heading.frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        }
    }
}

struct PageHead: View {
    @EnvironmentObject var desk: Desk
    @Environment(\.dynamicTypeSize) private var type
    var title: String?
    var backRowAction: String?
    var performBackRowAction: (() -> Void)?

    init(title: String? = nil, backRowAction: String? = nil, performBackRowAction: (() -> Void)? = nil) {
        self.title = title
        self.backRowAction = backRowAction
        self.performBackRowAction = performBackRowAction
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !type.isAccessibilitySize {
                HStack(spacing: 14) {
                    back.fixedSize()
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    action.fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        back.fixedSize()
                        Spacer(minLength: 0)
                        action.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 0) { back; action }
                }
                heading
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var back: some View { BackAction { desk.pop() } }

    @ViewBuilder private var heading: some View {
        if let title {
            Text(verbatim: title).font(.headline).fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading).accessibilityAddTraits(.isHeader)
        }
    }

    @ViewBuilder private var action: some View {
        if let backRowAction, let performBackRowAction { TextAction(backRowAction, performBackRowAction) }
    }
}

struct BackAction: View {
    @Environment(\.isEnabled) private var enabled
    var color: Color = .brand
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Glyph(name: "Back", size: 12)
                Text(verbatim: L("Back")).font(.subheadline.weight(.semibold))
            }.foregroundStyle(enabled ? color : .secondaryInk)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(BillowPress())
    }
}

struct ShelfHeader<Accessory: View>: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.dynamicTypeSize) private var type
    let showsSearch: Bool
    let accessory: Accessory

    init(showsSearch: Bool = false, @ViewBuilder accessory: () -> Accessory) {
        self.showsSearch = showsSearch
        self.accessory = accessory()
    }

    init(showsSearch: Bool) where Accessory == EmptyView {
        self.init(showsSearch: showsSearch) { EmptyView() }
    }

    var body: some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        VStack(alignment: .leading, spacing: 12) {
            layout {
                if showsSearch {
                    searchButton
                } else {
                    accessory.frame(maxWidth: .infinity, alignment: .leading)
                }
                Button { desk.openPlans() } label: {
                    HStack(spacing: 7) {
                        Text(verbatim: L("Billow Plus")).font(.subheadline.weight(.bold))
                        Glyph(name: "Back", size: 10, forward: true)
                    }
                    .padding(.horizontal, 15).padding(.vertical, 8).frame(minHeight: 46)
                    .foregroundStyle(Color.actionLabel).background(Color.actionFill, in: RoundedRectangle(cornerRadius: 15))
                    .contentShape(Rectangle())
                }.buttonStyle(BillowPress()).accessibilityHint(Text(verbatim: L("View membership plans")))
            }
            if showsSearch { accessory }
        }
    }

    private var searchButton: some View {
        Button { desk.push(.search) } label: {
            HStack(spacing: 9) {
                Glyph(name: "Search", size: 17).foregroundStyle(Color.brand)
                Text(verbatim: L("Search files")).font(.subheadline.weight(.medium))
            }.padding(.horizontal, 13).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                .foregroundStyle(Color.ink).background(Color.surface, in: RoundedRectangle(cornerRadius: 15))
                .overlay {
                    RoundedRectangle(cornerRadius: 15).strokeBorder(Color.hairline)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
        }.buttonStyle(BillowPress())
    }
}

struct ViewSwitcher<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var indicator
    @State private var selectionTick = false
    init(values: [Value], selection: Binding<Value>, title: @escaping (Value) -> String) {
        self.values = values
        self._selection = selection
        self.title = title
    }
    var body: some View {
        let layout =
            type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        layout {
            ForEach(values, id: \.self) { value in
                Button {
                    guard selection != value else { return }
                    selection = value
                    selectionTick.toggle()
                } label: {
                    Text(verbatim: title(value)).font(.subheadline.weight(selection == value ? .semibold : .medium))
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(selection == value ? Color.brand : .secondaryInk)
                        .padding(.horizontal, 6).padding(.vertical, 5).frame(maxWidth: .infinity, minHeight: 44)
                        .background {
                            if selection == value {
                                RoundedRectangle(cornerRadius: 13).fill(Color.surface)
                                    .matchedGeometryEffect(id: "selection", in: indicator)
                            }
                        }.contentShape(Rectangle())
                }.buttonStyle(BillowPress()).accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }.padding(4).controlGlass(in: RoundedRectangle(cornerRadius: 17))
            .animation(reduceMotion ? nil : .snappy(duration: 0.23), value: selection)
            .sensoryFeedback(.selection, trigger: selectionTick)
    }
}

private struct ColumnHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}
private struct DockClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}
private struct ActiveTabKey: EnvironmentKey {
    static let defaultValue = true
}
extension EnvironmentValues {
    var billowTabActive: Bool {
        get { self[ActiveTabKey.self] }
        set { self[ActiveTabKey.self] = newValue }
    }
    fileprivate var columnHeight: CGFloat {
        get { self[ColumnHeightKey.self] }
        set { self[ColumnHeightKey.self] = newValue }
    }
    var dockClearance: CGFloat {
        get { self[DockClearanceKey.self] }
        set { self[DockClearanceKey.self] = newValue }
    }
}

struct IndexTabFace: View {
    let color: Color

    var body: some View {
        Image("IndexTab").renderingMode(.template)
            .resizable(capInsets: EdgeInsets(top: 11, leading: 46, bottom: 5, trailing: 9), resizingMode: .stretch)
            .foregroundStyle(color).flipsForRightToLeftLayoutDirection(true)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct EmptyShelf: View {
    let glyph: String
    let title: String
    let detail: String
    let compact: Bool
    let actionTitle: String?
    let action: (() -> Void)?
    @Environment(\.columnHeight) private var columnHeight
    @Environment(\.dynamicTypeSize) private var type

    init(
        _ glyph: String, title: String, detail: String = "", compact: Bool = false,
        actionTitle: String? = nil, action: (() -> Void)? = nil
    ) {
        self.glyph = glyph
        self.title = title
        self.detail = detail
        self.compact = compact
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        if compact {
            let layout =
                type.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            layout {
                emblem
                VStack(alignment: .leading, spacing: 4) {
                    message
                    if let actionTitle, let action { TextAction(actionTitle, action) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                emblem.padding(.bottom, 22)
                VStack(alignment: .leading, spacing: 7) { message }
                    .multilineTextAlignment(.leading).frame(maxWidth: 330, alignment: .leading)
                if let actionTitle, let action {
                    Button(action: action) {
                        Text(verbatim: actionTitle).font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center).padding(.horizontal, 18).padding(.vertical, 7)
                            .frame(minWidth: 44, minHeight: 44).foregroundStyle(Color.brand)
                            .controlGlass(in: Capsule(), interactive: true, tint: Color.brand.opacity(0.13))
                    }.buttonStyle(BillowPress()).padding(.top, 18)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, minHeight: min(222, columnHeight * 0.30), alignment: .leading)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 22))
            .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(Color.hairline, lineWidth: 0.75).allowsHitTesting(false) }
        }
    }

    private var emblem: some View {
        Glyph(name: glyph, size: compact ? 23 : 29)
            .foregroundStyle(Color.brand)
            .padding(.top, compact ? 0 : 5)
            .frame(width: compact ? 46 : 62, height: compact ? 46 : 48)
            .background {
                if compact {
                    RoundedRectangle(cornerRadius: 13).fill(Color.tintPaper)
                } else {
                    IndexTabFace(color: .tintPaper)
                }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var message: some View {
        Text(verbatim: title).font(compact ? .headline : .title2.weight(.semibold)).tracking(compact ? -0.2 : -0.6)
            .foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        if !detail.isEmpty {
            Text(verbatim: detail).font(.subheadline).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private actor CoverImages {
    static let shared = CoverImages()
    private let cache = NSCache<NSString, UIImage>()
    private let session = URLSession(configuration: .ephemeral)
    init() { cache.countLimit = 180 }

    func load(_ url: URL, scope: String) async -> UIImage? {
        let key = (scope + "|" + url.absoluteString) as NSString
        if let image = cache.object(forKey: key) { return image }
        if url.isFileURL {
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 144, height: 144),
                                                       scale: 1, representationTypes: .thumbnail)
            guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage else { return nil }
            cache.setObject(image, forKey: key)
            return image
        }
        guard Wire.url(url.absoluteString) != nil else { return nil }
        do {
            let (bytes, response) = try await session.bytes(from: url)
            defer { bytes.task.cancel() }
            let limit = 12 * 1024 * 1024
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.url?.scheme?.lowercased() == "https", response.expectedContentLength <= Int64(limit) else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { return nil }
                data.append(byte)
            }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 144]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let image = UIImage(cgImage: thumb)
            cache.setObject(image, forKey: key)
            return image
        } catch { return nil }
    }
}

struct FileBadge: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @State private var thumbnail: UIImage?

    let item: Entry
    var format: String? = nil
    private var current: Entry { item.node.flatMap { drive.inventory?.nodes[$0] } ?? item }
    private var ext: String { format ?? (item.name as NSString).pathExtension.uppercased() }
    private var symbol: String? { item.kind == .folder ? "Folder" : (ext.isEmpty || ext.count > 5 ? "Document" : nil) }
    private var colors: (ink: Color, fill: Color) {
        if item.kind == .folder { return (.brand, .tintPaper) }
        if item.kind == .video { return (.fileVideo, .videoTint) }
        if ext == "PDF" { return (.filePDF, .pdfTint) }
        return (.secondaryInk, .insetSurface)
    }
    var body: some View {
        Group {
            if let symbol {
                Glyph(name: symbol, size: 20)
            } else {
                Text(verbatim: ext).font(.system(size: 11, weight: .bold, design: .monospaced)).tracking(-0.25)
            }
        }.frame(width: 46, height: 44).foregroundStyle(colors.ink)
            .background(colors.fill, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill().frame(width: 46, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
            .accessibilityHidden(true)
            .task(id: current) {
                thumbnail = nil
                let local = desk.device.book.files.first { $0.id == item.id }
                var candidates: [URL] = []
                if let local, !local.package, [.video, .image].contains(item.kind) { candidates.append(desk.device.url(local)) }
                if let cover = current.cover ?? item.cover { candidates.append(cover) }
                if current.kind == .image, let original = current.original, !candidates.contains(original) { candidates.append(original) }
                var result: UIImage?
                for url in candidates {
                    if Task.isCancelled { return }
                    result = await CoverImages.shared.load(url, scope: desk.scope)
                    if result != nil { break }
                }
                if result == nil, !Task.isCancelled, let code = current.source,
                   let next = await drive.fallbackCover(code), !candidates.contains(next), !Task.isCancelled {
                    result = await CoverImages.shared.load(next, scope: desk.scope)
                }
                if !Task.isCancelled { thumbnail = result }
            }
    }
}

struct EntryRow: View {
    let item: Entry
    var format: String? = nil
    var subtitle: String? = nil
    var open: () -> Void
    var trailing: (() -> Void)? = nil
    var selected: Bool? = nil
    var optionsLabel: String? = nil
    var showsDisclosure = false
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button(action: open) {
                    HStack(spacing: 12) {
                        FileBadge(item: item, format: format)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.name).font(.body.weight(.medium))
                                .lineLimit(type.isAccessibilitySize ? nil : (showsDisclosure ? 3 : 2))
                                .truncationMode(.middle)
                            Text(verbatim: subtitle ?? item.displaySize).font(.caption).monospacedDigit()
                                .foregroundStyle(Color.secondaryInk)
                        }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                        if trailing == nil && (item.kind == .folder || showsDisclosure) {
                            Glyph(name: "Back", size: 12, forward: true).foregroundStyle(Color.secondaryInk)
                        }
                    }.padding(.vertical, 9).frame(minHeight: 64).contentShape(Rectangle())
                }.buttonStyle(BillowPress())
                if let trailing {
                    if let selected {
                        SelectionControl(selected: selected, name: item.name, action: trailing)
                    } else {
                        IconAction(
                            glyph: "More", label: optionsLabel ?? (L("More") + " · " + item.name),
                            color: .secondaryInk, action: trailing)
                    }
                }
            }
            Hairline().padding(.leading, 56)
        }
    }
}

struct CheckField: View {
    var selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(selected ? Color.actionFill : .surface)
            if selected {
                Glyph(name: "Selected", size: 14).foregroundStyle(Color.actionLabel)
                    .transition(reduceMotion ? .identity : .scale(scale: 0.65).combined(with: .opacity))
            } else {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondaryInk, lineWidth: 1.25)
            }
        }.frame(width: 23, height: 23).accessibilityHidden(true)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: selected)
    }
}
struct SelectionControl: View {
    let selected: Bool
    let name: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            CheckField(selected: selected).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: L("Select") + " " + name))
        .accessibilityValue(Text(verbatim: L(selected ? "Selected" : "Not selected")))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct RuleButton: View {
    let title: String
    var value = ""
    var destructive = false
    var showsDisclosure = true
    var showsDivider = true
    var action: () -> Void
    @Environment(\.dynamicTypeSize) private var type
    init(title: String, value: String = "", destructive: Bool = false, showsDisclosure: Bool = true,
         showsDivider: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.value = value
        self.destructive = destructive
        self.showsDisclosure = showsDisclosure
        self.showsDivider = showsDivider
        self.action = action
    }
    var body: some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 10) {
                    layout {
                        Text(verbatim: title).font(.body).foregroundStyle(destructive ? Color.ember : .ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !value.isEmpty {
                            Text(verbatim: value).font(.subheadline).foregroundStyle(Color.secondaryInk)
                        }
                    }
                    if showsDisclosure { Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.secondaryInk) }
                }.fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                    .padding(.vertical, 8).frame(minHeight: 50).contentShape(Rectangle())
            }.buttonStyle(BillowPress())
            if showsDivider { Hairline() }
        }
    }
}

struct Meter: View {
    let fraction: Double
    var tint: Color = .brand
    var track: Color = .insetSurface
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(tint).frame(
                    width: geometry.size.width * CGFloat(min(1, max(0, fraction.isFinite ? fraction : 0))))
            }
        }.frame(height: 5).accessibilityHidden(true)
    }
}

struct TransferSuccessArt: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    var body: some View {
        Image(decorative: "TransferComplete").resizable().scaledToFit()
            .offset(y: revealed || reduceMotion ? 0 : 8)
            .opacity(revealed || reduceMotion ? 1 : 0.4)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: revealed)
            .onAppear { revealed = true }
            .accessibilityHidden(true)
    }
}

struct LoadingGlyph: View {
    var size: CGFloat = 20
    var color: Color = .brand
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.billowTabActive) private var tabActive
    @State private var turning = false

    var body: some View {
        Glyph(name: "BillowLoading", size: size)
            .foregroundStyle(color)
            .rotationEffect(.degrees(turning ? 360 : 0))
            .animation(turning ? .linear(duration: 0.95).repeatForever(autoreverses: false) : nil, value: turning)
            .onChange(of: phase == .active && tabActive && !reduceMotion, initial: true) { _, active in
                turning = active
            }
            .onDisappear { turning = false }
            .allowsHitTesting(false)
    }
}

struct ProgressMessage: View {
    let line: String
    var body: some View {
        HStack(spacing: 12) {
            LoadingGlyph()
            Text(verbatim: line).font(.subheadline.weight(.medium)).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

struct FileRetry: View {
    let message: String?
    let retry: @MainActor () async -> Void
    @State private var retrying = false

    var body: some View {
        if retrying {
            ProgressMessage(line: L("Loading files…"))
        } else if let message {
            Problem(message: message, retry: refresh)
        } else {
            TextAction(L("Refresh"), refresh)
        }
    }

    private func refresh() {
        guard !retrying else { return }
        retrying = true
        Task {
            await retry()
            retrying = false
        }
    }
}

struct Problem: View {
    let message: String
    let retry: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: message).font(.subheadline).foregroundStyle(Color.ember)
            TextAction(L("Retry"), retry)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct Column<Content: View, Header: View>: View {
    @Environment(\.dockClearance) private var dockClearance
    let width: CGFloat
    let spacing: CGFloat
    let canvas: Color
    let dismissKeyboard: (() -> Void)?
    let header: Header?
    let content: Content
    init(width: CGFloat = 720, spacing: CGFloat = 20, canvas: Color = .paper, dismissKeyboard: (() -> Void)? = nil,
         header: Header?, @ViewBuilder content: () -> Content) {
        self.width = width
        self.spacing = spacing
        self.canvas = canvas
        self.dismissKeyboard = dismissKeyboard
        self.header = header
        self.content = content()
    }
    init(width: CGFloat = 720, spacing: CGFloat = 20, canvas: Color = .paper, dismissKeyboard: (() -> Void)? = nil,
         @ViewBuilder content: () -> Content) where Header == EmptyView {
        self.init(width: width, spacing: spacing, canvas: canvas, dismissKeyboard: dismissKeyboard,
                  header: nil, content: content)
    }
    var body: some View {
        GeometryReader { geometry in
            let safe = geometry.safeAreaInsets
            let margins = geometry.billowContentMargins
            let leading = max(safe.leading + 20, margins.leading)
            let trailing = max(safe.trailing + 20, margins.trailing)
            // Editable pages keep SwiftUI's keyboard-adjusted lower boundary.
            let edges: Edge.Set = dismissKeyboard == nil ? .all : [.top, .horizontal]
            let bottom = (dismissKeyboard == nil ? safe.bottom : 0) + dockClearance
            ZStack(alignment: .top) {
                ScrollView {
                    VStack(spacing: 0) {
                        if let header {
                            header
                                .frame(maxWidth: width, alignment: .leading)
                                .padding(.leading, leading).padding(.trailing, trailing)
                                .padding(.top, safe.top + 12).padding(.bottom, 20)
                                .frame(maxWidth: .infinity)
                                .background(canvas, ignoresSafeAreaEdges: [])
                        }
                        VStack(alignment: .leading, spacing: spacing) { content }
                            .frame(maxWidth: width, alignment: .leading)
                            .padding(.leading, leading).padding(.trailing, trailing)
                            .padding(.top, header == nil ? safe.top + 12 : 22)
                            .padding(.bottom, bottom + 20)
                            .frame(maxWidth: .infinity)
                    }
                    .frame(minHeight: dismissKeyboard == nil ? nil : geometry.size.height + safe.top, alignment: .top)
                    .background { if let dismissKeyboard { KeyboardBackdrop(dismiss: dismissKeyboard) } }
                }
                .contentMargins(.bottom, bottom, for: .scrollIndicators)
                .environment(\.columnHeight, geometry.size.height)
                if safe.top > 0 {
                    canvas.frame(height: safe.top)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .ignoresSafeArea(.container, edges: edges)
        }.scrollDismissesKeyboard(.interactively)
            .background { canvas.ignoresSafeArea(.container) }.foregroundStyle(Color.ink)
    }
}

extension GeometryProxy {
    var billowContentMargins: EdgeInsets {
        if #available(iOS 27.1, *) { return contentMargins(for: .container, edges: .horizontal) }
        return EdgeInsets()
    }
}

// The hit target sits behind the form. Fields, selection handles, buttons and scrolling keep their normal gestures.
struct KeyboardBackdrop: View {
    let dismiss: () -> Void
    var body: some View {
        Color.clear.contentShape(Rectangle()).onTapGesture(perform: dismiss).accessibilityHidden(true)
    }
}

private struct Margins: Equatable {
    var leading: CGFloat = 0, trailing: CGFloat = 0, top: CGFloat = 0, bottom: CGFloat = 0
}
private struct MarginsKey: PreferenceKey {
    static let defaultValue = Margins()
    static func reduce(value: inout Margins, nextValue: () -> Margins) { value = nextValue() }
}
private struct BarProtection: ViewModifier {
    let atTop: Bool
    @State private var margins = Margins()
    @Environment(\.layoutDirection) private var direction
    init(atTop: Bool) { self.atTop = atTop }
    func body(content: Content) -> some View {
        content.padding(.leading, margins.leading).padding(.trailing, margins.trailing).padding(.top, margins.top)
            .padding(.bottom, margins.bottom)
            .frame(maxWidth: .infinity)
            .background {
                GeometryReader { g in
                    Color.clear.preference(key: MarginsKey.self, value: Self.avoid(g, atTop: atTop, direction: direction)).allowsHitTesting(
                        false
                    ).accessibilityHidden(true)
                }
            }.onPreferenceChange(MarginsKey.self) { margins = $0 }
    }
    static func avoid(_ proxy: GeometryProxy, atTop: Bool, direction: LayoutDirection) -> Margins {
        guard #available(iOS 27.1, *) else { return Margins() }
        let bounds = CGRect(origin: .zero, size: proxy.size)
        let regions = proxy.reservedRegions(kind: .division) + proxy.reservedRegions(kind: .occlusion)
        var slices = [bounds]
        var inset = Margins()
        for r in regions where r.isActive {
            let hit = bounds.intersection(r.frame)
            guard !hit.isNull, hit.width > 0, hit.height > 0 else { continue }
            if hit.width > bounds.width * 0.8 {
                if atTop {
                    inset.top = max(inset.top, hit.maxY)
                } else {
                    inset.bottom = max(inset.bottom, bounds.maxY - hit.minY)
                }
            } else {
                slices = slices.flatMap { s -> [CGRect] in
                    guard s.intersects(hit) else { return [s] }
                    return [
                        CGRect(x: s.minX, y: 0, width: max(0, hit.minX - s.minX), height: s.height),
                        CGRect(x: hit.maxX, y: 0, width: max(0, s.maxX - hit.maxX), height: s.height),
                    ].filter { $0.width > 0 }
                }
            }
        }
        if let best = slices.max(by: { $0.width < $1.width }) {
            let left = best.minX, right = bounds.maxX - best.maxX
            inset.leading = direction == .rightToLeft ? right : left
            inset.trailing = direction == .rightToLeft ? left : right
        }
        return inset
    }
}
private struct ControlGlass<Outline: InsettableShape>: ViewModifier {
    let shape: Outline
    let interactive: Bool
    let tint: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(shape: Outline, interactive: Bool, tint: Color?) {
        self.shape = shape
        self.interactive = interactive
        self.tint = tint
    }

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(tint == nil ? Color.surface : .tintPaper, in: shape)
                .overlay { shape.strokeBorder(Color.hairline).allowsHitTesting(false) }
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(tint).interactive(interactive && !reduceMotion), in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
                .background(tint ?? Color.clear, in: shape)
                .overlay { shape.strokeBorder(Color.hairline).allowsHitTesting(false) }
        }
    }
}

extension View {
    func billowCover(cornerRadius: CGFloat) -> some View {
        background {
            GeometryReader { geometry in
                Color.feature.overlay {
                    Image("GlassCover").resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }.clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
    func controlGlass<S: InsettableShape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(ControlGlass(shape: shape, interactive: interactive, tint: tint))
    }
    func fieldSurface(focused: Bool = false) -> some View {
        padding(.horizontal, 16).padding(.vertical, 3).frame(minHeight: 54)
            .background(focused ? Color.surface : .insetSurface, in: RoundedRectangle(cornerRadius: 15))
            .overlay {
                RoundedRectangle(cornerRadius: 15).strokeBorder(
                    focused ? Color.brand : .hairline, lineWidth: focused ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
    }
    func protectedBar(atTop: Bool = false) -> some View { modifier(BarProtection(atTop: atTop)) }
}
