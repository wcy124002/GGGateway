import SwiftUI
import UIKit

extension AppAppearanceMode {
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

private struct AppPresentationTheme: ViewModifier {
    @EnvironmentObject private var container: AppContainer

    func body(content: Content) -> some View {
        let config = container.config
        content
            .preferredColorScheme(config.appearanceMode.preferredColorScheme)
            .tint(AppTheme.accent)
    }
}

extension View {
    func appPresentationTheme() -> some View {
        modifier(AppPresentationTheme())
    }
}

enum AppTheme {
    static let cardRadius: CGFloat = 16
    static let innerRadius: CGFloat = 12
    static let pillRadius: CGFloat = 999

    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    private static func hex(_ value: UInt32, alpha: CGFloat = 1.0) -> UIColor {
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return UIColor(red: r, green: g, blue: b, alpha: alpha)
    }

    static let background = dynamic(light: hex(0xF2F3F7), dark: hex(0x0A0B0D))
    static let surface = dynamic(light: hex(0xFFFFFF), dark: hex(0x16171B))
    static let secondarySurface = dynamic(light: hex(0xF2F3F7), dark: hex(0x202126))
    static let tertiarySurface = dynamic(light: hex(0xE8EAF0), dark: hex(0x2C2E35))
    static let recessedSurface = dynamic(light: hex(0xF4F5F8), dark: hex(0x101115))

    // 温和文字层级
    static let textPrimary = dynamic(light: hex(0x111318), dark: hex(0xF1F2F4))
    static let textSecondary = dynamic(light: hex(0x5B606A), dark: hex(0xA0A5AE))
    static let textMuted = dynamic(light: hex(0x747984), dark: hex(0x8E949E))
    static let captureSyntaxKey = dynamic(light: hex(0x7A3E9D), dark: hex(0xD7A6F2))
    static let captureSyntaxString = dynamic(light: hex(0x1D7A55), dark: hex(0x8FD6AE))
    static let captureSyntaxScalar = dynamic(light: hex(0xB0560B), dark: hex(0xF2B37A))

    // 极细边界线
    static let hairline = dynamic(light: hex(0x111318, alpha: 0.08), dark: hex(0xFFFFFF, alpha: 0.06))
    static let strongBorder = dynamic(light: hex(0x111318, alpha: 0.14), dark: hex(0xFFFFFF, alpha: 0.12))

    // 语义色：去荧光刺眼，采用克制的半透明语义层
    static let success = dynamic(light: hex(0x1D8A4B), dark: hex(0x47C27E))
    static let successSoft = dynamic(light: hex(0x1D8A4B, alpha: 0.10), dark: hex(0x47C27E, alpha: 0.12))
    static let successBorder = dynamic(light: hex(0x1D8A4B, alpha: 0.22), dark: hex(0x47C27E, alpha: 0.24))

    static let warning = dynamic(light: hex(0xEA7300), dark: hex(0xFF9F38))
    static let warningSoft = dynamic(light: hex(0xEA7300, alpha: 0.11), dark: hex(0xFF9F38, alpha: 0.14))
    static let warningBorder = dynamic(light: hex(0xEA7300, alpha: 0.24), dark: hex(0xFF9F38, alpha: 0.28))
    static let toolInput = dynamic(light: hex(0x7C3AED), dark: hex(0xA78BFA))
    static let thinking = dynamic(light: hex(0xEA7300), dark: hex(0xFF9F38))
    static let brandStar = dynamic(light: hex(0xE89F12), dark: hex(0xF8BC34))
    static let progressTrack = dynamic(light: hex(0x111318, alpha: 0.08), dark: hex(0xFFFFFF, alpha: 0.10))

    static let danger = dynamic(light: hex(0xE02424), dark: hex(0xF06A72))
    static let dangerSoft = dynamic(light: hex(0xE02424, alpha: 0.10), dark: hex(0xF06A72, alpha: 0.14))
    static let dangerBorder = dynamic(light: hex(0xE02424, alpha: 0.24), dark: hex(0xF06A72, alpha: 0.28))

    static func tierColor(for tier: AccountTier) -> Color {
        switch tier {
        case .free:
            return thinking
        case .pro, .proTrial:
            return dynamic(light: hex(0x2563EB), dark: hex(0x60A5FA))
        case .ultra, .ultraTrial:
            return dynamic(light: hex(0xDC2626), dark: hex(0xF87171))
        case .unknown:
            return textSecondary
        }
    }

    // 品牌粉色主题
    static let accent = dynamic(light: hex(0xDD2E6C), dark: hex(0xFF87B3))
    static let accentSoft = dynamic(light: hex(0xDD2E6C, alpha: 0.10), dark: hex(0xFF87B3, alpha: 0.14))
    static let accentBorder = dynamic(light: hex(0xDD2E6C, alpha: 0.28), dark: hex(0xFF87B3, alpha: 0.34))
    static let accentContrast = dynamic(light: hex(0xFFFFFF), dark: hex(0x2A0C1A))

    static let brandMarkBands: (outer: Color, middle: Color, inner: Color) = (
        dynamic(light: hex(0xE53978), dark: hex(0xEB96B5)),
        dynamic(light: hex(0xF47FA9), dark: hex(0xBE5B81)),
        dynamic(light: hex(0xFBC5D9), dark: hex(0x782E4B))
    )

    static func serviceButtonColors(
        isRunning: Bool,
        isStarting: Bool
    ) -> (outer: Color, pad: Color, icon: Color) {
        if isRunning {
            return (
                dynamic(light: hex(0xEC7A84), dark: hex(0xA8454E)),
                dynamic(light: hex(0xFDF0F2), dark: hex(0x2A1418)),
                dynamic(light: hex(0xD73847), dark: hex(0xF77981))
            )
        }
        if isStarting {
            return (
                dynamic(light: hex(0xF2A916), dark: hex(0xE89F12)),
                dynamic(light: hex(0xFFF6EB), dark: hex(0x251B10)),
                dynamic(light: hex(0xEA7300), dark: hex(0xFF9F38))
            )
        }
        return (
            dynamic(light: hex(0xF278A3), dark: hex(0xBE5B81)),
            dynamic(light: hex(0xFCECF2), dark: hex(0x28141E)),
            dynamic(light: hex(0xDD2E6C), dark: hex(0xFF94BC))
        )
    }
}

struct SurfaceCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.hairline, lineWidth: 1)
        )
    }
}

struct StatusPill: View {
    let title: String
    let color: Color
    var backgroundColor: Color? = nil
    var borderColor: Color? = nil
    var glowingDot: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .shadow(color: glowingDot ? color.opacity(0.65) : .clear, radius: glowingDot ? 3 : 0)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(backgroundColor ?? color.opacity(0.11))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(borderColor ?? color.opacity(0.24), lineWidth: 1)
        )
    }
}

struct DotStatusText: View {
    let title: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }
}

struct SectionEyebrow: View {
    let text: String
    var systemImage: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AppTheme.textMuted)
            }
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textSecondary)
        }
    }
}
