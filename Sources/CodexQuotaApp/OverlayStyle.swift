import AppKit
import SwiftUI

// ImageRenderer can't sample another window. Offline QA exercises the solid fallback.
#if DEBUG
private let hasWindowServerBackdrop = ProcessInfo.processInfo.environment["CODEX_QUOTA_QA_RENDER"] == nil
#else
private let hasWindowServerBackdrop = true
#endif

/// One backdrop for the entire nonactivating panel. Light and text are drawn above it.
private struct DesktopBlur: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .hudWindow
        view.appearance = NSAppearance(named: .darkAqua)
        view.state = .active
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        view.layer?.cornerCurve = .continuous
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.layer?.cornerRadius = radius
    }
}

struct OverlaySurface: View {
    var radius: CGFloat
    var density: Double
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shell = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let opaque = solid || contrast == .increased || !hasWindowServerBackdrop
        ZStack {
            if opaque {
                shell.fill(Palette.base)
            } else {
                DesktopBlur(radius: radius)
                // The saved 70–100% control adjusts the dark tint, without dimming the text.
                shell.fill(Palette.base.opacity(0.38 + (density - 0.7) * 1.6))
                shell.fill(LinearGradient(colors: [.white.opacity(0.085), .clear, .black.opacity(0.12)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                GeometryReader { proxy in
                    let width = proxy.size.width
                    shell.fill(RadialGradient(colors: [Palette.aqua.opacity(0.145), .clear],
                                              center: UnitPoint(x: 0.12, y: 0.17),
                                              startRadius: 0, endRadius: width * 0.52))
                    shell.fill(RadialGradient(colors: [Color(red: 0.26, green: 0.48, blue: 0.86).opacity(0.19), .clear],
                                              center: UnitPoint(x: 0.99, y: 0.02),
                                              startRadius: 0, endRadius: width * 0.64))
                }
            }
            if contrast == .increased {
                shell.strokeBorder(.white.opacity(0.7), lineWidth: 1.5)
            } else {
                shell.strokeBorder(LinearGradient(stops: [
                    .init(color: .white.opacity(0.46), location: 0),
                    .init(color: .white.opacity(0.15), location: 0.31),
                    .init(color: .white.opacity(0.055), location: 0.65),
                    .init(color: .white.opacity(0.19), location: 1)
                ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Use the system material for controls. Static data stays on the continuous backdrop.
struct LiquidSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color?
    var interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        if #available(macOS 26, *), hasWindowServerBackdrop, !solid, contrast != .increased {
            content.glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.42), .white.opacity(0.08),
                                                .white.opacity(0.06), .white.opacity(0.24)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 0.65
                    ).allowsHitTesting(false)
                }
        } else {
            content
                .background {
                    shape.fill(Color(red: 0.17, green: 0.21, blue: 0.29))
                    shape.fill(tint ?? Color.clear)
                    shape.strokeBorder(.white.opacity(contrast == .increased ? 0.57 : 0.18), lineWidth: 0.75)
                }
        }
    }
}

extension View {
    func liquid<S: InsettableShape>(in shape: S, tint: Color? = nil, interactive: Bool = true) -> some View {
        modifier(LiquidSurface(shape: shape, tint: tint, interactive: interactive))
    }

    /// Local to the button so a shared glass container can't composite over its label.
    func segmentHighlight(_ selected: Bool, in namespace: Namespace.ID) -> some View {
        background {
            if selected {
                Color.clear
                    .liquid(in: Capsule(), tint: Palette.accent.opacity(0.23))
                    .matchedGeometryEffect(id: "highlight", in: namespace)
            }
        }
    }

    func insetSurface<S: InsettableShape>(in shape: S) -> some View {
        background {
            shape.fill(.black.opacity(0.12))
            shape.strokeBorder(LinearGradient(colors: [.black.opacity(0.18), .white.opacity(0.13)],
                                               startPoint: .top, endPoint: .bottom), lineWidth: 0.65)
        }
    }
}

struct PanelSymbol: View {
    let name: String
    let color: Color
    let scale: CGFloat

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 16 * scale, weight: .medium))
            .foregroundStyle(color)
            .frame(width: 29 * scale, height: 29 * scale)
            .background {
                Circle().fill(color.opacity(0.105))
            }
            .accessibilityHidden(true)
    }
}

struct TerminalMark: View {
    let scale: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7.5 * scale, style: .continuous)
        ZStack {
            shape.fill(LinearGradient(colors: [.white, Color(red: 0.83, green: 0.92, blue: 0.96)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
            shape.strokeBorder(.white.opacity(0.44), lineWidth: 0.7)
            Path { path in
                path.move(to: CGPoint(x: 6 * scale, y: 7.5 * scale))
                path.addLine(to: CGPoint(x: 10.8 * scale, y: 12 * scale))
                path.addLine(to: CGPoint(x: 6 * scale, y: 16.5 * scale))
                path.move(to: CGPoint(x: 13 * scale, y: 16.5 * scale))
                path.addLine(to: CGPoint(x: 18.5 * scale, y: 16.5 * scale))
            }
            .stroke(Palette.ink, style: StrokeStyle(lineWidth: 2.1 * scale, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 24 * scale, height: 24 * scale)
        .shadow(color: .black.opacity(0.13), radius: 2 * scale, y: 1 * scale)
        .accessibilityHidden(true)
    }
}

enum Palette {
    static let base = Color(red: 0.039, green: 0.059, blue: 0.084)
    static let ink = Color(red: 0.08, green: 0.13, blue: 0.17)
    static let primary = Color(red: 0.978, green: 0.988, blue: 1.00)
    static let secondary = Color(red: 0.76, green: 0.82, blue: 0.86)
    static let muted = Color(red: 0.61, green: 0.68, blue: 0.73)
    static let accent = Color(red: 0.43, green: 0.78, blue: 1.0)
    static let aqua = Color(red: 0.42, green: 0.96, blue: 0.77)
    static let live = Color(red: 0.42, green: 0.94, blue: 0.73)
    static let standard = Color(red: 0.64, green: 0.78, blue: 0.97)
    static let fast = Color(red: 0.45, green: 0.92, blue: 0.85)
    static let track = Color.white.opacity(0.12)
    static let warning = Color(red: 1, green: 0.79, blue: 0.43)
    static let critical = Color(red: 1, green: 0.47, blue: 0.48)
    static let divider = Color.white.opacity(0.14)
}
