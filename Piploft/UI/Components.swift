import SwiftUI

extension Color {
    static let paper = Color("Paper"), surface = Color("Surface"), ink = Color("Ink")
    static let secondaryInk = Color("SecondaryInk"), brand = Color("Accent")
    static let actionFill = Color("Action"), actionLabel = Color("OnAction")
    static let tintPaper = Color("TintPaper"), hairline = Color("Rule"), ember = Color("Ember")
    static let insetSurface = Color("Inset"), feature = Color("Feature"), dangerFill = Color("DangerFill")
    static let fileVideo = Color("VideoInk"), videoTint = Color("VideoTint")
    static let filePDF = Color("PDFInk"), pdfTint = Color("PDFTint")
}

struct Hairline: View {
    @Environment(\.displayScale) private var scale
    var body: some View { Rectangle().fill(Color.hairline).frame(height: 1 / max(scale, 1)).accessibilityHidden(true) }
}

struct LoftButton: ButtonStyle {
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
        let fill = primary ? (destructive ? Color.dangerFill : .actionFill) : .surface
        let label = primary ? Color.actionLabel : (destructive ? .ember : .ink)
        return configuration.label.font(.body.weight(.semibold)).multilineTextAlignment(.center)
            .padding(.horizontal, 18).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(enabled || isLoading ? label : .secondaryInk)
            .background(enabled || isLoading ? fill : .insetSurface, in: RoundedRectangle(cornerRadius: 16))
            .overlay { if !primary { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.hairline).allowsHitTesting(false) } }
            .opacity(configuration.isPressed ? 0.76 : 1)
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
                .multilineTextAlignment(.leading).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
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
        }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: label))
    }
}

struct Wordmark: View {
    var body: some View {
        HStack(spacing: 9) {
            Image("Mark").resizable().frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 9)).accessibilityHidden(true)
            Text(verbatim: Settings.displayName).font(.system(.title2, design: .serif, weight: .semibold)).tracking(-0.8)
        }.accessibilityElement(children: .combine)
    }
}

struct SectionLine: View {
    let title: String
    var action: String? = nil
    var run: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: title).font(.title3.weight(.semibold)).tracking(-0.45).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let action, let run { TextAction(action, run) }
        }.frame(minHeight: 36)
    }
}

struct PageHead: View {
    @EnvironmentObject var desk: Desk
    var title: String
    var back = false
    var plus = false
    var backRowAction: String? = nil
    var performBackRowAction: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: back ? 4 : 0) {
            if back {
                HStack(spacing: 12) {
                    Button {
                        desk.pop()
                    } label: {
                        HStack(spacing: 6) {
                            Glyph(name: "Back", size: 12)
                            Text(verbatim: L("Back")).font(.subheadline.weight(.medium))
                        }
                        .foregroundStyle(Color.brand).frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    }.buttonStyle(.plain)
                    if let backRowAction, let performBackRowAction {
                        Spacer(minLength: 0)
                        TextAction(backRowAction, performBackRowAction)
                    }
                }
            }
            HStack(alignment: .center, spacing: 12) {
                Text(verbatim: title).font(.system(.largeTitle, design: .serif, weight: .semibold)).tracking(-1.15)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
                if plus {
                    Button {
                        desk.openPlans()
                    } label: {
                        Text(verbatim: "Plus").font(.subheadline.weight(.bold)).tracking(-0.25)
                            .padding(.horizontal, 14).padding(.vertical, 6)
                            .foregroundStyle(Color.brand).controlGlass(in: Capsule(), interactive: true, tint: Color.brand.opacity(0.1))
                            .frame(minWidth: 44, minHeight: 44)
                    }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: L("View membership plans")))
                }
            }
        }
    }
}

struct ViewSwitcher<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var indicator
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
                    selection = value
                } label: {
                    Text(verbatim: title(value)).font(.subheadline.weight(selection == value ? .semibold : .regular))
                        .foregroundStyle(selection == value ? Color.brand : .secondaryInk)
                        .padding(.horizontal, 6).padding(.vertical, 5).frame(maxWidth: .infinity, minHeight: 44)
                        .background {
                            if selection == value {
                                RoundedRectangle(cornerRadius: 13).fill(Color.tintPaper)
                                    .matchedGeometryEffect(id: "selection", in: indicator)
                            }
                        }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }.padding(4).controlGlass(in: RoundedRectangle(cornerRadius: 17))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: selection)
    }
}

private struct ColumnHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}
extension EnvironmentValues {
    fileprivate var columnHeight: CGFloat {
        get { self[ColumnHeightKey.self] }
        set { self[ColumnHeightKey.self] = newValue }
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
                    }.buttonStyle(.plain).padding(.top, 18)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, minHeight: min(272, columnHeight * 0.34), alignment: .leading)
            .background(Color.tintPaper.opacity(0.65), in: RoundedRectangle(cornerRadius: 24))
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
        Text(verbatim: title).font(compact ? .headline : .system(.title2, design: .serif, weight: .semibold)).tracking(compact ? -0.2 : -0.6)
            .foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        if !detail.isEmpty {
            Text(verbatim: detail).font(.subheadline).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct FileBadge: View {
    let item: Entry
    private var ext: String { (item.name as NSString).pathExtension.uppercased() }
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
            .background(colors.fill, in: RoundedRectangle(cornerRadius: 12)).accessibilityHidden(true)
    }
}

struct EntryRow: View {
    let item: Entry
    var subtitle: String? = nil
    var open: () -> Void
    var trailing: (() -> Void)? = nil
    var selected: Bool? = nil
    var optionsLabel: String? = nil
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button(action: open) {
                    HStack(spacing: 12) {
                        FileBadge(item: item)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.name).font(.body.weight(.medium)).lineLimit(2)
                            Text(verbatim: subtitle ?? item.displaySize).font(.caption).monospacedDigit()
                                .foregroundStyle(Color.secondaryInk)
                        }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                        if trailing == nil && item.kind == .folder {
                            Glyph(name: "Back", size: 12, forward: true).foregroundStyle(Color.secondaryInk)
                        }
                    }.padding(.vertical, 9).frame(minHeight: 64).contentShape(Rectangle())
                }.buttonStyle(.plain)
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
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(selected ? Color.actionFill : .surface)
            if selected {
                Glyph(name: "Selected", size: 14).foregroundStyle(Color.actionLabel)
            } else {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondaryInk, lineWidth: 1.25)
            }
        }.frame(width: 23, height: 23).accessibilityHidden(true)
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
        .buttonStyle(.plain).accessibilityLabel(Text(verbatim: L("Select") + " " + name))
        .accessibilityValue(Text(verbatim: L(selected ? "Selected" : "Not selected")))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct RuleButton: View {
    let title: String
    var value = ""
    var destructive = false
    var action: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 10) {
                    Text(verbatim: title).font(.body).foregroundStyle(destructive ? Color.ember : .ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !value.isEmpty { Text(verbatim: value).font(.subheadline).foregroundStyle(Color.secondaryInk) }
                    Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.secondaryInk)
                }.multilineTextAlignment(.leading).padding(.vertical, 7).frame(minHeight: 50).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Hairline()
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

struct ProgressMessage: View {
    let line: String
    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).tint(.brand)
            Text(verbatim: line).font(.subheadline).foregroundStyle(Color.secondaryInk)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12).accessibilityElement(
            children: .combine)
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
struct Column<Content: View>: View {
    let width: CGFloat
    let spacing: CGFloat
    let canvas: Color
    let dismissKeyboard: (() -> Void)?
    let content: Content
    init(width: CGFloat = 720, spacing: CGFloat = 20, canvas: Color = .paper, dismissKeyboard: (() -> Void)? = nil,
         @ViewBuilder content: () -> Content) {
        self.width = width
        self.spacing = spacing
        self.canvas = canvas
        self.dismissKeyboard = dismissKeyboard
        self.content = content()
    }
    var body: some View {
        GeometryReader { geometry in
            let insets = geometry.billowContentMargins
            ScrollView {
                VStack(alignment: .leading, spacing: spacing) { content }
                    .environment(\.columnHeight, geometry.size.height)
                    .frame(maxWidth: width, alignment: .leading)
                    .padding(.leading, max(20, insets.leading)).padding(.trailing, max(20, insets.trailing))
                    .padding(.top, 16).padding(.bottom, 28)
                    .frame(maxWidth: .infinity, minHeight: dismissKeyboard == nil ? nil : geometry.size.height,
                        alignment: .top)
                    .background { if let dismissKeyboard { KeyboardBackdrop(dismiss: dismissKeyboard) } }
            }
        }.scrollDismissesKeyboard(.interactively).background(canvas).foregroundStyle(Color.ink)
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
    func body(content: Content) -> some View {
        content.padding(.leading, margins.leading).padding(.trailing, margins.trailing).padding(.top, margins.top)
            .padding(.bottom, margins.bottom)
            .frame(maxWidth: .infinity)
            .background {
                GeometryReader { g in
                    Color.clear.preference(key: MarginsKey.self, value: Self.avoid(g, atTop: atTop)).allowsHitTesting(
                        false
                    ).accessibilityHidden(true)
                }
            }.onPreferenceChange(MarginsKey.self) { margins = $0 }
    }
    static func avoid(_ proxy: GeometryProxy, atTop: Bool) -> Margins {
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
            inset.leading = best.minX
            inset.trailing = bounds.maxX - best.maxX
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
