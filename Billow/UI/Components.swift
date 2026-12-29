import SwiftUI
import ImageIO
import QuickLookThumbnailing

extension Color {
    init(billowRGB value: UInt32) {
        self.init(red: Double((value >> 16) & 255) / 255,
                  green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }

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

extension TransferLimits {
    func uploadWarning(for bytes: Int64) -> String? {
        guard let maximum, !allowsUpload(size: bytes) else { return nil }
        if requiresPlusForUploads { return L("Uploads require Plus.") }
        let size = formatBytes(bytes)
        let limit = formatBytes(maximum)
        // A file just over the byte limit may round to the same label as the limit.
        if size == limit {
            return String(format: L("This file exceeds the %@ limit."), locale: appLocale, limit)
        }
        return String(format: L("%@ exceeds the %@ limit per file."), locale: appLocale, size, limit)
    }
}

// Keep the measured summary independent of the button's ideal width, including
// when a localized action grows or a progress indicator appears.
struct SelectionSummary: View {
    let count: String
    let size: String

    var body: some View {
        let quantity = Text(verbatim: count).font(.subheadline.weight(.medium)).foregroundStyle(Color.secondaryInk)
        let amount = Text(verbatim: size).font(.body.weight(.semibold)).foregroundStyle(Color.ink)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                quantity.fixedSize()
                Spacer(minLength: 0)
                amount.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) { quantity; amount }
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }
}

extension View {
    // The content inset belongs to the material. The second inset belongs to
    // the page and must not disappear when the actions move into the scroll view.
    func fileActionCard(top: CGFloat = 16) -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.top, top).padding(.bottom, 16)
            .billowFrost(radius: 26)
    }

    func pinnedFileActions(in geometry: GeometryProxy, width: CGFloat) -> some View {
        let margins = geometry.billowContentMargins
        let safe = geometry.safeAreaInsets
        return self.frame(maxWidth: width)
            .padding(.leading, max(20, margins.leading - safe.leading))
            .padding(.trailing, max(20, margins.trailing - safe.trailing))
            .padding(.top, 8).padding(.bottom, 12)
            .protectedBar()
            .layoutPriority(1)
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
            .scaleEffect(pressed && !reduceMotion ? 0.985 : 1)
            .opacity(pressed ? (reduceMotion ? 0.74 : 0.89) : 1)
            .animation(reduceMotion ? nil : (pressed ? .easeOut(duration: 0.07) : .smooth(duration: 0.2)), value: pressed)
    }
}

struct BillowPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(PressFeedback(pressed: configuration.isPressed))
    }
}

struct BillowButton: ButtonStyle {
    let primary: Bool
    let destructive: Bool
    let compact: Bool
    // A supplied state reserves room for activity even before the operation starts.
    let isLoading: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    init(primary: Bool = false, destructive: Bool = false, isLoading: Bool? = nil, compact: Bool = false) {
        self.primary = primary
        self.destructive = destructive
        self.isLoading = isLoading
        self.compact = compact
    }
    func makeBody(configuration: Configuration) -> some View {
        let loading = isLoading == true
        let active = enabled || loading
        let fill: Color = destructive ? .dangerFill : .actionFill
        let label: Color = primary ? .actionLabel : (destructive ? .ember : .brand)
        let face = RoundedRectangle(cornerRadius: compact ? 14 : 17, style: .continuous)
        let inset: CGFloat = isLoading == nil ? (compact ? 14 : 16) : (compact ? 32 : 38)
        return configuration.label
        .font((compact ? Font.subheadline : .body).weight(.semibold)).multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, inset).padding(.vertical, compact ? 8 : 12)
        .frame(minWidth: 44, maxWidth: compact ? nil : .infinity, minHeight: compact ? 44 : 52)
        .foregroundStyle(active ? label : .secondaryInk)
        .overlay(alignment: .leading) {
            if loading {
                LoadingGlyph(size: compact ? 16 : 19, color: label)
                    .padding(.leading, compact ? 10 : 13).transition(.opacity)
            }
        }
        .background {
            if !active {
                face.fill(Color.insetSurface)
            } else if opaque || contrast == .increased {
                face.fill(primary ? fill : .surface)
            } else if #available(iOS 26.0, *) {
                Color.clear.glassEffect(.regular.tint(primary ? fill : label.opacity(0.065))
                    .interactive(enabled && !loading && !reduceMotion), in: face)
            } else if primary {
                face.fill(fill)
                    .shadow(color: fill.opacity(configuration.isPressed ? 0.04 : 0.15), radius: 6, y: 3)
            } else {
                face.fill(.regularMaterial).overlay { face.fill(label.opacity(0.055)) }
            }
        }
        .overlay {
            if !primary || !active {
                face.strokeBorder(contrast == .increased ? Color.secondaryInk :
                                    (active ? label.opacity(0.19) : Color.hairline), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(face)
        .modifier(PressFeedback(pressed: configuration.isPressed && enabled && !loading))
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
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Glyph(name: glyph, size: glyph == "More" ? 21 : 18).foregroundStyle(enabled ? color : .secondaryInk)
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
                HStack(spacing: 8) {
                    ZStack(alignment: .leading) { action.hidden().accessibilityHidden(true); back }
                    Spacer(minLength: 0)
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    ZStack(alignment: .trailing) { Color.clear.frame(width: 44, height: 1); action }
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
                heading.frame(maxWidth: .infinity)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var back: some View { BackAction { desk.pop() } }

    @ViewBuilder private var heading: some View {
        if let title {
            Text(verbatim: title).font(.title3.weight(.semibold)).tracking(-0.35)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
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
            Glyph(name: "Back", size: 18).foregroundStyle(enabled ? color : .secondaryInk)
                .frame(width: 44, height: 44)
                .controlGlass(in: Circle(), interactive: enabled).contentShape(Circle())
        }.buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: L("Back")))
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
        let home = Accessory.self == EmptyView.self
        let layout = type >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        VStack(alignment: .leading, spacing: 12) {
            layout {
                if showsSearch {
                    Text(verbatim: L(home ? "Home" : "Files"))
                        .font(.title2.weight(.semibold)).tracking(-0.5)
                        .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
                } else {
                    accessory.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 8) {
                    if !home {
                        IconAction(glyph: "Search", label: L("Search"), color: .brand) { desk.push(.search) }
                    }
                    plansButton
                }
            }
            if home && showsSearch { searchButton }
            if !home && showsSearch { accessory }
        }
    }

    private var plansButton: some View {
        Button { desk.openPlans() } label: {
            HStack(spacing: 6) {
                Text(verbatim: L("Billow Plus")).font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Glyph(name: "Back", size: 10, forward: true)
            }
            .foregroundStyle(Color.brand)
            .padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 44)
            .controlGlass(in: Capsule(), interactive: true, tint: Color.brand.opacity(0.08))
            .contentShape(Capsule())
        }
        .buttonStyle(BillowPress()).layoutPriority(1)
        .accessibilityHint(Text(verbatim: L("View membership plans")))
    }

    private var searchButton: some View {
        Button { desk.push(.search) } label: {
            HStack(spacing: 10) {
                Glyph(name: "Search", size: 18).foregroundStyle(Color.brand)
                Text(verbatim: L("Search files")).font(.body)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .foregroundStyle(Color.secondaryInk)
            .controlGlass(in: RoundedRectangle(cornerRadius: 17, style: .continuous), interactive: true)
            .contentShape(Rectangle())
        }.buttonStyle(BillowPress())
    }
}

struct ViewSwitcher<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @Namespace private var indicator
    @State private var selectionTick = false
    @State private var width: CGFloat = 0
    @GestureState private var preview: Value?
    private var stacked: Bool { type.isAccessibilitySize }
    private var solid: Bool { opaque || contrast == .increased }
    private var highlighted: Value { preview ?? selection }

    init(values: [Value], selection: Binding<Value>, title: @escaping (Value) -> String) {
        self.values = values
        self._selection = selection
        self.title = title
    }

    var body: some View {
        // Keep the labels outside the refracting layer. On a material toolbar
        // a shared glass container can wash out the selected label entirely.
        buttons
        .padding(4)
        .background(Color.brand.opacity(solid ? 0.16 : 0.11), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .simultaneousGesture(slide, including: stacked || !enabled ? .subviews : .all)
        .sensoryFeedback(.selection, trigger: selectionTick)
    }

    private var buttons: some View {
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        return layout {
            ForEach(values, id: \.self) { value in
                let active = value == highlighted
                Button { choose(value) } label: {
                    Text(verbatim: title(value)).font(.subheadline.weight(active ? .semibold : .medium))
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(active ? Color.brand : .secondaryInk)
                        .padding(.horizontal, 6).padding(.vertical, 5).frame(maxWidth: .infinity, minHeight: 44)
                        .background { if active { lens } }
                        .contentShape(Rectangle())
                }.buttonStyle(BillowPress()).accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: preview == nil ? 0.22 : 0.13), value: highlighted)
    }

    private var lens: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return shape.fill(Color.surface.opacity(solid ? 1 : 0.94))
            .overlay { shape.strokeBorder(solid ? Color.brand : Color.hairline, lineWidth: solid ? 1 : 0.5) }
            .shadow(color: Color.ink.opacity(solid ? 0 : 0.08), radius: 3, y: 1)
            .matchedGeometryEffect(id: "selector", in: indicator)
            .allowsHitTesting(false)
    }

    // Preview while scrubbing. Do not launch data loads until the user lifts a finger.
    private var slide: some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .local)
            .updating($preview) { drag, value, _ in value = hit(drag) }
            .onEnded { drag in if let value = hit(drag) { choose(value) } }
    }

    private func hit(_ drag: DragGesture.Value) -> Value? {
        guard enabled, !stacked, width > 8, !values.isEmpty,
              abs(drag.translation.width) > 1.4 * abs(drag.translation.height),
              abs(drag.translation.height) < 44 else { return nil }
        let fraction = min(1, max(0, (drag.location.x - 4) / (width - 8)))
        let slot = min(values.count - 1, Int(fraction * CGFloat(values.count)))
        return values[direction == .rightToLeft ? values.count - 1 - slot : slot]
    }

    private func choose(_ value: Value) {
        guard enabled, selection != value else { return }
        selection = value
        selectionTick.toggle()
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

struct BillowIllustration: View {
    let name: String
    init(_ name: String) { self.name = name }

    var body: some View {
        let weight: (saturation: Double, brightness: Double) = switch name {
        case "DriveHarbor", "StorageBox", "PlusCrown", "SkyVoyage": (0.76, 0.085)
        case "FilesEmpty", "UploadPaper", "TransferComplete", "WatchEmpty", "SearchMiss", "LinkOrbit": (1, 0)
        default: (0.85, 0.05)
        }
        Image(decorative: name).renderingMode(.original).resizable().scaledToFit()
            .saturation(weight.saturation).brightness(weight.brightness).accessibilityHidden(true)
    }
}

struct EmptyShelf: View {
    let glyph: String
    let title: String
    let detail: String
    let compact: Bool
    let actionTitle: String?
    let artwork: String?
    let action: (() -> Void)?
    @Environment(\.columnHeight) private var columnHeight
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.verticalSizeClass) private var verticalSize

    init(
        _ glyph: String, title: String, detail: String = "", compact: Bool = false,
        actionTitle: String? = nil, artwork: String? = nil, action: (() -> Void)? = nil
    ) {
        self.glyph = glyph
        self.title = title
        self.detail = detail
        self.compact = compact
        self.actionTitle = actionTitle
        self.artwork = artwork
        self.action = action
    }

    var body: some View {
        if compact {
            let layout = type.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
            layout {
                emblem(width: 84)
                labels(centered: false)
            }.padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ViewThatFits(in: .horizontal) {
                if verticalSize == .compact && !type.isAccessibilitySize {
                    HStack(spacing: 24) {
                        emblem(width: 148)
                        labels(centered: false).frame(width: 288)
                    }.fixedSize(horizontal: true, vertical: true)
                }
                VStack(spacing: 16) {
                    emblem(width: type.isAccessibilitySize ? 108 : min(156, max(132, columnHeight * 0.26)))
                    labels(centered: true).frame(maxWidth: 332)
                }
            }
            .padding(.vertical, verticalSize == .compact ? 6 : 22)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func emblem(width: CGFloat) -> some View {
        if let artwork {
            BillowIllustration(artwork).frame(maxWidth: width, maxHeight: width)
        } else {
            Glyph(name: glyph, size: compact ? 24 : 36).foregroundStyle(Color.brand)
        }
    }

    private func labels(centered: Bool) -> some View {
        VStack(alignment: centered ? .center : .leading, spacing: 6) {
            Text(verbatim: title).font(compact ? .headline : .title2.weight(.semibold))
                .tracking(compact ? -0.2 : -0.5).foregroundStyle(Color.ink)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if !detail.isEmpty {
                Text(verbatim: detail).font(.subheadline).foregroundStyle(Color.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                if compact {
                    TextAction(actionTitle, action)
                } else {
                    Button(action: action) { Text(verbatim: actionTitle) }
                        .buttonStyle(BillowButton(primary: true)).frame(maxWidth: 290).padding(.top, 10)
                }
            }
        }
        .multilineTextAlignment(centered ? .center : .leading)
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }
}

private actor CoverImages {
    static let shared = CoverImages()
    private let cache = NSCache<NSString, UIImage>()
    private let session = URLSession(configuration: .ephemeral)
    init() {
        cache.countLimit = 150
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    private func cacheImage(_ image: UIImage, key: NSString) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 288 * 288 * 4
        cache.setObject(image, forKey: key, cost: cost)
    }

    func load(_ url: URL, scope: String, pixels: Int) async -> UIImage? {
        let key = (scope + "|\(pixels)|" + url.absoluteString) as NSString
        if let image = cache.object(forKey: key) { return image }
        if url.isFileURL {
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: CGFloat(pixels), height: CGFloat(pixels)),
                                                       scale: 1, representationTypes: .thumbnail)
            guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage else { return nil }
            cacheImage(image, key: key)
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
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: pixels]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let image = UIImage(cgImage: thumb)
            cacheImage(image, key: key)
            return image
        } catch { return nil }
    }
}

private struct CoverRequest: Equatable {
    let scope: String
    let pixels: Int
    var urls: [URL] = []
    var fallback: String?

    mutating func append(_ url: URL?) {
        if let url, !urls.contains(url) { urls.append(url) }
    }

    mutating func append(_ entry: Entry) {
        append(entry.cover)
        if entry.kind == .image { append(entry.original) }
    }
}

struct FileBadge: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @State private var loaded: (request: CoverRequest, image: UIImage)?

    let item: Entry
    var format: String? = nil
    var gallery = false
    var previewSize: CGSize? = nil
    var immersive = false
    var localFolder: FolderPreview? = nil

    private var current: Entry { item.node.flatMap { drive.inventory?.nodes[$0] } ?? item }
    private var ext: String { format ?? (item.name as NSString).pathExtension.uppercased() }
    private var colors: (ink: Color, fill: Color) {
        if item.kind == .video { return (.fileVideo, .videoTint) }
        if ext == "PDF" { return (.filePDF, .pdfTint) }
        return (.secondaryInk, .insetSurface)
    }

    private var folder: FolderPreview? {
        if let localFolder { return localFolder }
        guard item.kind == .folder, let id = item.node, let inventory = drive.inventory,
              let node = inventory.nodes[id], node.kind == .folder, !drive.isLocked(node),
              node.childrenSyncStatus != 1, item.childrenSyncStatus != 1 else { return nil }
        if let summary = inventory.folderPreviews[id] { return summary }
        // A share or a folder still syncing has no reliable zero count.
        return node.needsStorageScan ? nil : FolderPreview()
    }

    private func request(for folder: FolderPreview?) -> CoverRequest {
        let pixels = immersive ? 1080 : (gallery || previewSize != nil ? 540 : 288)
        var request = CoverRequest(scope: desk.scope, pixels: pixels)
        let isFolder = item.kind == .folder
        if isFolder && (folder?.count == 0 || drive.isLocked(current)) { return request }
        let media = isFolder ? folder?.media : current
        if let media {
            if isFolder && drive.isLocked(media) { return request }
            if media.node == nil, media.source == nil, media.kind == .image || media.kind == .video,
               let file = desk.device.book.files.first(where: { $0.id == media.id }), !file.package {
                request.append(desk.device.url(file))
            }
            request.append(media)
            if media.kind != .document || media.isAudio {
                request.fallback = media.source ?? (isFolder ? nil : item.source)
            }
        }
        if isFolder { request.append(current.cover) }
        request.append(item)
        return request
    }

    var body: some View {
        let summary = folder
        let key = request(for: summary)
        let image = loaded?.request == key ? loaded?.image : nil
        Group {
            if item.kind == .folder {
                FolderStack(image: image, count: summary?.count, grid: gallery)
            } else if immersive {
                LinearGradient(colors: [Color(billowRGB: 0x24346B), Color(billowRGB: 0x4361C7)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay { if let image { CoverPhoto(image: image) } }
            } else {
                file(image)
            }
        }
        .frame(width: gallery ? nil : (previewSize?.width ?? 50), height: previewSize?.height ?? (gallery ? 112 : 48))
        .frame(maxWidth: gallery ? .infinity : nil)
        .accessibilityHidden(true)
        .task(id: key) {
            if loaded?.request == key { return }
            loaded = nil
            for url in key.urls {
                guard !Task.isCancelled else { return }
                if let result = await CoverImages.shared.load(url, scope: key.scope, pixels: key.pixels) {
                    if !Task.isCancelled { loaded = (key, result) }
                    return
                }
            }
            if !Task.isCancelled, let code = key.fallback, let url = await drive.fallbackCover(code),
               !Task.isCancelled, !key.urls.contains(url),
               let result = await CoverImages.shared.load(url, scope: key.scope, pixels: key.pixels), !Task.isCancelled {
                loaded = (key, result)
            }
        }
    }

    private func file(_ image: UIImage?) -> some View {
        let glyph = item.kind == .image ? "PhotoImport" : item.canExportMedia ? "Play" : "Document"
        return colors.fill.overlay {
            if let image {
                CoverPhoto(image: image)
            } else {
                VStack(spacing: 2) {
                    Glyph(name: glyph, size: gallery ? 34 : 19)
                    if item.kind == .document && !ext.isEmpty && ext.count <= 5 {
                        Text(verbatim: ext).font(.system(size: gallery ? 12 : 9, weight: .bold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }
                }.foregroundStyle(colors.ink)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: gallery ? 12 : 8.5, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            let duration = (current.duration ?? item.duration).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            if item.kind == .video && previewSize == nil && (image != nil || duration != nil) {
                HStack(spacing: 3) {
                    if image != nil && (gallery || duration == nil) { Glyph(name: "Play", size: gallery ? 10 : 8) }
                    if let duration {
                        Text(verbatim: playbackTime(duration))
                            .font(.system(size: gallery ? 10.5 : 9, weight: .semibold)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.76)
                    }
                }
                .padding(.horizontal, gallery ? 7 : 4).padding(.vertical, gallery ? 4 : 2)
                .foregroundStyle(.white).background(.black.opacity(0.62), in: Capsule())
                .padding(gallery ? 6 : 2)
            }
        }
    }
}

private struct CoverPhoto: View {
    let image: UIImage
    var body: some View {
        GeometryReader { proxy in
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height).clipped()
        }.allowsHitTesting(false)
    }
}

private struct FolderStack: View {
    let image: UIImage?
    let count: Int?
    let grid: Bool
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    private var blue: Color { Color(billowRGB: dark ? 0x4964E4 : 0x314DC7) }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let middle = RoundedRectangle(cornerRadius: grid ? 11 : 8, style: .continuous)
            let front = RoundedRectangle(cornerRadius: grid ? 12 : 8.5, style: .continuous)
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: grid ? 11 : 7.5, style: .continuous)
                    .fill(blue)
                    .frame(width: width * 0.84, height: grid ? 88 : 35)
                    .rotationEffect(.degrees(4.6))
                    .offset(x: grid ? 6 : 3, y: grid ? -17 : -8)
                middle.fill(Color(billowRGB: dark ? 0x34477A : 0xB8CCFF))
                    .overlay(middle.strokeBorder(.white.opacity(dark ? 0.22 : 0.65), lineWidth: 1))
                    .frame(width: width * 0.91, height: grid ? 90 : 36)
                    .rotationEffect(.degrees(2.3))
                    .offset(x: grid ? 3 : 1.5, y: grid ? -10 : -4.5)
                LinearGradient(colors: [Color(billowRGB: dark ? 0x253050 : 0xF2F6FF),
                                        Color(billowRGB: dark ? 0x1C2338 : 0xE4ECFF)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay {
                        if let image {
                            CoverPhoto(image: image)
                        } else {
                            VStack(spacing: 3) {
                                Glyph(name: "DockFiles", size: grid ? 23 : 18)
                                if grid && count == 0 {
                                    Text(verbatim: L("Empty")).font(.system(size: 10, weight: .semibold))
                                }
                            }.foregroundStyle(Color(billowRGB: dark ? 0x8FA4FF : 0x314DC7))
                        }
                    }
                    .frame(width: width, height: grid ? 92 : 37)
                    .clipShape(front)
                    .overlay(front.strokeBorder(.white.opacity(dark ? 0.22 : 1), lineWidth: grid ? 2 : 1.5))
                    .overlay(alignment: grid ? .bottomLeading : .bottomTrailing) {
                        if image != nil || (count ?? 0) > 0 { badge }
                    }
                    .shadow(color: dark ? .black.opacity(0.52) : Color(billowRGB: 0x182662).opacity(0.18), radius: 8, y: 4)
            }.frame(width: width, height: proxy.size.height, alignment: .bottom)
        }.clipped()
    }

    @ViewBuilder private var badge: some View {
        if grid {
            HStack(spacing: 4) {
                Glyph(name: "DockFilesSelected", size: 11)
                if let count {
                    Text(verbatim: count.formatted(.number.locale(appLocale)))
                        .font(.system(size: 10, weight: .semibold)).lineLimit(1)
                }
            }
            .foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 3)
            .background(blue, in: Capsule()).padding(6)
        } else {
            Glyph(name: "DockFilesSelected", size: 10).foregroundStyle(.white)
                .frame(width: 15, height: 15)
                .background(blue, in: RoundedRectangle(cornerRadius: 4.5)).padding(2)
        }
    }
}

struct GridCaption: View {
    let title: String
    let detail: String
    var hasAction = false
    @ScaledMetric(relativeTo: .footnote) private var titleSize: CGFloat = 13.5
    @ScaledMetric(relativeTo: .caption) private var detailSize: CGFloat = 11.5
    @ScaledMetric(relativeTo: .footnote) private var titleHeight: CGFloat = 32

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(.system(size: titleSize, weight: .semibold))
                .lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                .frame(height: titleHeight, alignment: .topLeading)
            Text(verbatim: detail).font(.system(size: detailSize)).monospacedDigit()
                .foregroundStyle(Color.secondaryInk).lineLimit(1).truncationMode(.tail)
        }
        .padding(.trailing, hasAction ? 44 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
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
    var showsDivider = true
    var localFolder: FolderPreview? = nil
    var trailingGlyph = "More"
    var removeCopy: (() -> Void)? = nil
    var removeBookmark: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button(action: open) {
                    HStack(spacing: 12) {
                        FileBadge(item: item, format: format, localFolder: localFolder)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.name).font(.body.weight(.medium))
                                .lineLimit(type.isAccessibilitySize ? nil : (showsDisclosure ? 3 : 2))
                                .truncationMode(.middle)
                            HStack(spacing: 5) {
                                if removeBookmark == nil && subtitle?.contains(L("Bookmarked")) == true { Glyph(name: "FavoriteMark", size: 12).foregroundStyle(Color.brand) }
                                Text(verbatim: subtitle ?? item.displaySize)
                                if item.canExportMedia, let duration = item.duration, duration > 0 {
                                    Text(verbatim: "· " + playbackTime(duration)).fixedSize()
                                }
                            }.font(.caption).monospacedDigit()
                                .foregroundStyle(Color.secondaryInk)
                        }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                        if trailing == nil && (item.kind == .folder || showsDisclosure) {
                            Glyph(name: "Back", size: 12, forward: true).foregroundStyle(Color.secondaryInk)
                        }
                    }.padding(.vertical, 9).frame(minHeight: 64).contentShape(Rectangle())
                }.buttonStyle(BillowPress())
                if let removeCopy {
                    IconAction(glyph: "CleanShelf", label: L("Delete") + " · " + item.name + " · " + (subtitle ?? ""),
                               color: .ember, action: removeCopy)
                }
                if let removeBookmark {
                    IconAction(glyph: "FavoriteMark", label: L("Remove bookmark") + " · " + item.name,
                               color: .brand, action: removeBookmark)
                }
                if let trailing {
                    if let selected {
                        SelectionControl(selected: selected, name: item.name, action: trailing)
                    } else {
                        IconAction(
                            glyph: trailingGlyph, label: optionsLabel ?? (L("More") + " · " + item.name),
                            color: .brand, action: trailing)
                    }
                }
            }
            if showsDivider { Hairline().padding(.leading, 62) }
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
    let glyph: String?
    var value = ""
    var destructive = false
    var showsDisclosure = true
    var showsDivider = true
    var action: () -> Void
    @Environment(\.dynamicTypeSize) private var type
    init(title: String, glyph: String? = nil, value: String = "", destructive: Bool = false, showsDisclosure: Bool = true,
         showsDivider: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.glyph = glyph
        self.value = value
        self.destructive = destructive
        self.showsDisclosure = showsDisclosure
        self.showsDivider = showsDivider
        self.action = action
    }
    var body: some View {
        let name = Text(verbatim: title).font(.body).foregroundStyle(destructive ? Color.ember : .ink)
        let detail = Text(verbatim: value).font(.subheadline).monospacedDigit().foregroundStyle(Color.secondaryInk)
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 12) {
                    if let glyph { Glyph(name: glyph, size: 20).foregroundStyle(Color.brand) }
                    if value.isEmpty {
                        name.frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            if !type.isAccessibilitySize {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    name.fixedSize()
                                    Spacer(minLength: 0)
                                    detail.fixedSize()
                                }
                            }
                            VStack(alignment: .leading, spacing: 4) { name; detail }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if showsDisclosure { Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.secondaryInk) }
                }.fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                    .padding(.vertical, 10).frame(minHeight: 54).contentShape(Rectangle())
            }.buttonStyle(BillowPress())
            if showsDivider { Hairline().padding(.leading, glyph == nil ? 0 : 32) }
        }
    }
}

struct Meter: View {
    let fraction: Double
    var tint: Color = .brand
    var track: Color = .insetSurface
    var height: CGFloat = 5
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(tint).frame(
                    width: geometry.size.width * CGFloat(min(1, max(0, fraction.isFinite ? fraction : 0))))
            }
        }.frame(height: height).accessibilityHidden(true)
    }
}

struct AvailableSpace: View {
    let bytes: Int64
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: formatBytes(bytes)).font(.largeTitle.weight(.semibold)).monospacedDigit()
                .tracking(-0.8).fixedSize(horizontal: false, vertical: true)
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(bytes)))
                .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: bytes)
            Text(verbatim: L("Available")).font(.subheadline).foregroundStyle(Color.secondaryInk)
        }
        .accessibilityElement(children: .combine)
    }
}

// Storage bars consistently represent space used, including after a quota change.
struct StorageMeter: View {
    let used: Int64
    let capacity: Int64
    var base: Int64? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let fraction = Double(used) / Double(max(1, capacity))
        let amount = String(format: L("%@ of %@ used"), locale: appLocale,
                            formatBytes(used), formatBytes(capacity))
        let share = fraction.formatted(.percent.precision(.fractionLength(0...1)).locale(appLocale))
        VStack(alignment: .leading, spacing: 8) {
            if let base, base < capacity, capacity > 0 {
                let bonus = formatBytes(capacity - base)
                HStack(spacing: 4) {
                    Text(verbatim: L("Base storage") + " · " + formatBytes(base))
                    Spacer()
                    Text(verbatim: "+" + bonus).foregroundStyle(Color.brand)
                }.font(.caption.weight(.medium))
                GeometryReader { proxy in
                    let width = proxy.size.width * CGFloat(base) / CGFloat(capacity)
                    HStack(spacing: 0) {
                        Color.brand.frame(width: width)
                        Color.brand.opacity(0.28)
                    }
                }.frame(height: 5).clipShape(Capsule())
            }
            Meter(fraction: fraction, tint: used > capacity ? .ember : .brand, track: Color.secondaryInk.opacity(0.14))
                .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: fraction)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: amount).fixedSize()
                    Spacer(minLength: 0)
                    Text(verbatim: share).fontWeight(.medium).fixedSize()
                }
                Text(verbatim: amount + " · " + share).fixedSize(horizontal: false, vertical: true)
            }
            .font(.footnote).monospacedDigit().foregroundStyle(Color.secondaryInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
}

struct TransferSuccessArt: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    var body: some View {
        BillowIllustration("TransferComplete")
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

struct CloudWarning: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Glyph(name: "CloudWarning", size: 23)
            Text(verbatim: message).font(.callout.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .foregroundStyle(Color.ember)
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ember.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
    }
}

struct ProgressMessage: View {
    let line: String
    var centered = false
    var body: some View {
        HStack(spacing: 12) {
            LoadingGlyph()
            Text(verbatim: line).font(.subheadline.weight(.medium)).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(centered ? .center : .leading)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: centered ? .center : .leading)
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

struct ErrorStateView: View {
    let message: String
    var label = L("Retry")
    let action: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            BillowIllustration("SearchMiss").frame(width: 104, height: 98)
            Text(verbatim: message).font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.center)
            Button(action: action) { Text(verbatim: label) }
                .buttonStyle(BillowButton(primary: true)).frame(maxWidth: 268)
        }
        .padding(18).frame(maxWidth: .infinity).billowFrost(radius: 24)
    }
}

struct Problem: View {
    let message: String
    let retry: () -> Void
    var body: some View { ErrorStateView(message: message, action: retry) }
}

struct CloseControl: View {
    var label = L("Close")
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(verbatim: "×").font(.system(size: 25, weight: .medium)).frame(width: 44, height: 44)
                .foregroundStyle(Color.ink).controlGlass(in: Circle(), interactive: true).contentShape(Circle())
        }.buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: label))
    }
}
// A faint reflection from the same cover across the workspace gives the
// foreground glass some depth without putting artwork behind individual rows.
struct BillowBackdrop: View {
    var intensity: Double = 0.045
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Color.paper.overlay {
            if !opaque && contrast != .increased {
                GeometryReader { geometry in
                    Image(decorative: "GlassCover").resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped().opacity(scheme == .dark ? 1.5 * intensity : intensity)
                }
            }
        }
        .ignoresSafeArea(.container).allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct Column<Content: View, Header: View>: View {
    @Environment(\.dynamicTypeSize) private var type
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
            let pinned = geometry.size.height > 340 && !type.isAccessibilitySize
            let bottom = max(20, dockClearance)
            VStack(spacing: 0) {
                if pinned, let header {
                    header.frame(maxWidth: width)
                        .padding(.leading, leading).padding(.trailing, trailing)
                        .padding(.vertical, 8).protectedBar(atTop: true)
                        .background(.bar, ignoresSafeAreaEdges: .top)
                        .overlay(alignment: .bottom) { Hairline() }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: spacing) {
                        if !pinned, let header { header }
                        content
                    }
                    .frame(maxWidth: width, alignment: .leading)
                    .padding(.leading, leading).padding(.trailing, trailing)
                    .padding(.top, header == nil ? 10 : 12).padding(.bottom, bottom)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: dismissKeyboard == nil ? nil : geometry.size.height, alignment: .top)
                    .background { if let dismissKeyboard { KeyboardBackdrop(dismiss: dismissKeyboard) } }
                }
                .contentMargins(.bottom, bottom, for: .scrollIndicators)
                .environment(\.columnHeight, geometry.size.height)
            }
            .ignoresSafeArea(.container, edges: .horizontal)
        }.scrollDismissesKeyboard(.interactively)
            .background {
                if canvas == Color.paper { BillowBackdrop() }
                else { canvas.ignoresSafeArea(.container) }
            }.foregroundStyle(Color.ink)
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
// Flat frosted content stays legible behind the interactive controls.
private struct BillowFrost: ViewModifier {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            if opaque || contrast == .increased {
                outline.fill(Color.surface)
            } else {
                outline.fill(.regularMaterial)
                    .overlay { outline.fill(Color.surface.opacity(scheme == .dark ? 0.56 : 0.68)) }
                    .shadow(color: Color.ink.opacity(scheme == .dark ? 0 : 0.045), radius: 12, y: 5)
            }
        }
        .overlay {
            outline.strokeBorder(contrast == .increased ? Color.secondaryInk : Color.hairline.opacity(0.78),
                                 lineWidth: contrast == .increased ? 1 : 0.75)
                .allowsHitTesting(false)
        }
    }
}

private struct FieldSurface: ViewModifier {
    let focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let border = contrast == .increased ? Color.secondaryInk : .hairline
        content.padding(.horizontal, 15).padding(.vertical, 4).frame(minHeight: 54)
            .background {
                outline.fill(focused ? Color.surface : .insetSurface)
                    .shadow(color: Color.brand.opacity(focused ? 0.09 : 0), radius: 7, y: 2)
                    .overlay { outline.strokeBorder(focused ? Color.brand : border, lineWidth: focused ? 1.75 : 1) }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focused)
            }
            .tint(.brand)
    }
}

private struct ControlGlass<Outline: InsettableShape>: ViewModifier {
    let shape: Outline
    let interactive: Bool
    let tint: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.colorSchemeContrast) private var contrast

    init(shape: Outline, interactive: Bool, tint: Color?) {
        self.shape = shape
        self.interactive = interactive
        self.tint = tint
    }

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(tint == nil ? Color.surface : .tintPaper, in: shape)
                .overlay {
                    shape.strokeBorder(contrast == .increased ? Color.secondaryInk : Color.hairline)
                        .allowsHitTesting(false)
                }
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
    func billowFrost(radius: CGFloat) -> some View {
        modifier(BillowFrost(radius: radius))
    }

    func controlGlass<S: InsettableShape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(ControlGlass(shape: shape, interactive: interactive, tint: tint))
    }
    func fieldSurface(focused: Bool = false) -> some View {
        modifier(FieldSurface(focused: focused))
    }
    func protectedBar(atTop: Bool = false) -> some View { modifier(BarProtection(atTop: atTop)) }
}

// A horizontal swipe requests the same confirmation as the visible row action.
// Never delete a record as a side effect of scrolling or of finishing a drag.
private struct RemoveRecordSwipe: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var offset: CGFloat = 0
    let request: () -> Void

    private var sign: CGFloat { direction == .rightToLeft ? 1 : -1 }

    func body(content: Content) -> some View {
        content
            .offset(x: reduceMotion ? 0 : offset * sign)
            .background(alignment: .trailing) {
                if offset > 0 {
                    Text(verbatim: L("Remove record"))
                        .font(.caption.weight(.semibold)).foregroundStyle(Color.ember)
                        .frame(width: 88).multilineTextAlignment(.center)
                        .opacity(min(1, max(0, (offset - 62) / 26)))
                        .accessibilityHidden(true)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 24, coordinateSpace: .global)
                .updating($offset) { value, state, _ in
                    let distance = value.translation.width * sign
                    if !reduceMotion && distance > 2 * abs(value.translation.height) {
                        state = min(96, distance)
                    }
                }
                .onEnded { value in
                    let distance = value.translation.width * sign
                    guard distance >= 88, distance > 2 * abs(value.translation.height) else { return }
                    request()
                })
    }
}

extension View {
    func onRemoveRecordSwipe(_ request: @escaping () -> Void) -> some View {
        modifier(RemoveRecordSwipe(request: request))
    }
}
