import SwiftUI

struct FlowWrapLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            usedWidth = max(usedWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: proposal.width ?? usedWidth, height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let maxItemWidth = max(0, bounds.width)
            let size = subview.sizeThatFits(ProposedViewSize(width: maxItemWidth, height: nil))
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(width: min(size.width, maxItemWidth), height: size.height)
            )
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

struct FunctionChoices<Option: Identifiable & Equatable>: View {
    @Environment(\.dynamicTypeSize) private var textSize

    let options: [Option]
    @Binding var selection: Option
    var horizontal = false
    let title: (Option) -> String
    let icon: (Option) -> String

    var body: some View {
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            ForEach(options) { option in
                let selected = option == selection
                let accent = AppTheme.accent
                let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
                Button {
                    if !selected { selection = option }
                } label: {
                    Group {
                        if horizontal {
                            HStack(spacing: 6) {
                                Image(systemName: icon(option))
                                    .font(.subheadline.weight(.semibold))
                                    .accessibilityHidden(true)
                                Text(title(option))
                                    .font(.footnote.weight(selected ? .semibold : .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                        } else {
                            VStack(spacing: 5) {
                                Image(systemName: icon(option))
                                    .font(.callout.weight(.semibold))
                                    .accessibilityHidden(true)
                                Text(title(option))
                                    .font(.footnote.weight(selected ? .semibold : .medium))
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 5)
                        }
                    }
                    .foregroundStyle(selected ? accent : AppTheme.textSecondary)
                    .background(selected ? AppTheme.accentSoft : AppTheme.secondarySurface, in: shape)
                    .overlay(shape.strokeBorder(selected ? accent : AppTheme.hairline, lineWidth: selected ? 1.5 : 1))
                    .overlay(alignment: .topTrailing) {
                        if selected && !horizontal {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(accent)
                                .padding(6)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

struct GatewayTag: View {
    let title: String
    let color: Color
    var truncates: Bool = false

    var body: some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
            .fixedSize(horizontal: !truncates, vertical: true)
    }
}

struct StatusCodeTag: View {
    let title: String
    let color: Color
    var fixedThreeDigitSize: Bool = true

    var body: some View {
        if fixedThreeDigitSize {
            Text("325")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .hidden()
                .accessibilityHidden(true)
                .overlay {
                    Text(title)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(color)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
        } else {
            GatewayTag(title: title, color: color)
        }
    }
}

struct GatewayNotice<Actions: View>: View {
    let title: String
    let message: String
    let icon: String
    let tone: Color
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tone)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(tone)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                actions()
                    .font(.footnote.weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(tone.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(tone.opacity(0.22)))
    }
}

struct QuotaDayCaption: View {
    @EnvironmentObject private var invocations: InvocationStore
    let now: Date
    var showsCountdown = false

    var body: some View {
        Label(caption, systemImage: "clock")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(AppTheme.textSecondary)
            .onChangeCompat(of: InvocationDay.key(at: now), initial: true) { _ in invocations.refresh() }
    }

    private var caption: String {
        let refresh = InvocationDay.localRefreshTime(at: now)
        guard showsCountdown else { return "额度刷新时间 \(refresh)" }
        let next = InvocationDay.interval(at: now).end
        return "距额度刷新 \(GatewayTime.clock(Int(ceil(next.timeIntervalSince(now))))) · \(refresh)"
    }
}

struct GatewayDayGroup<Item>: Identifiable {
    let id: String
    let day: Date
    let items: [Item]
}

struct StickyDateHeader: View {
    let title: String
    var count: Int? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.textSecondary)
            Spacer(minLength: 4)
            if let count {
                Text("\(count.formatted()) 条")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AppTheme.textMuted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.background)
        .accessibilityAddTraits(.isHeader)
    }
}

enum GatewayTime {
    static func clock(_ seconds: Int) -> String {
        let value = max(0, seconds)
        return String(format: "%02d:%02d:%02d", value / 3_600, value / 60 % 60, value % 60)
    }

    static func latency(_ milliseconds: Int?) -> String {
        guard let milliseconds else { return "—" }
        if milliseconds < 1_000 { return "\(milliseconds) ms" }
        return String(format: "%.2f s", Double(milliseconds) / 1_000)
    }

    static func clockTime(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    static func fullDateTime(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d",
            c.year ?? 0, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    static func compactRowTime(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return clockTime(date, calendar: calendar)
        }
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(format: "%02d-%02d %02d:%02d", c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0)
    }

    static func dayKey(_ date: Date, calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: date)
    }

    static func dayHeader(_ day: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: day)
        let nowYear = calendar.component(.year, from: now)
        let year = c.year ?? 0
        let shortDate = "\(c.month ?? 1)月\(c.day ?? 1)日"
        if calendar.isDate(day, inSameDayAs: now) {
            return "今天 · \(shortDate)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "昨天 · \(shortDate)"
        }
        if year == nowYear {
            return shortDate
        }
        return "\(year)年\(shortDate)"
    }

    static func groupByDay<Item>(
        _ items: [Item],
        date: (Item) -> Date,
        calendar: Calendar = .current
    ) -> [GatewayDayGroup<Item>] {
        var buckets: [(day: Date, items: [Item])] = []
        for item in items {
            let day = dayKey(date(item), calendar: calendar)
            if let lastIndex = buckets.indices.last, buckets[lastIndex].day == day {
                buckets[lastIndex].items.append(item)
            } else {
                buckets.append((day: day, items: [item]))
            }
        }
        return buckets.enumerated().map { index, bucket in
            GatewayDayGroup(
                id: "\(index)-\(Int(bucket.day.timeIntervalSince1970))",
                day: bucket.day,
                items: bucket.items
            )
        }
    }
}

extension View {
    func gatewayToast(_ message: Binding<TransientMessage?>) -> some View {
        overlay(alignment: .bottom) {
            if let hint = message.wrappedValue {
                Label(hint.text, systemImage: "checkmark.circle.fill")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .dismissMessage(message)
    }
}

extension Bundle {
    var isGatewayDevBuild: Bool {
        #if DEBUG
        return true
        #else
        if let id = bundleIdentifier?.lowercased(), id.hasSuffix(".dev") { return true }
        if let displayName = infoDictionary?["CFBundleDisplayName"] as? String,
           displayName.lowercased().hasSuffix(" dev") { return true }
        return false
        #endif
    }

    var gatewayShortVersion: String? {
        guard let raw = infoDictionary?["CFBundleShortVersionString"] as? String, !raw.isEmpty else { return nil }
        return isGatewayDevBuild && !raw.hasSuffix("-dev") ? "\(raw)-dev" : raw
    }
}
