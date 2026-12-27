import AppKit
import CodexQuotaCore
import SwiftUI

enum TodayUsageGrouping: String, CaseIterable {
    case model, tier
    static let storageKey = "usage.today.grouping"
    var label: String { self == .model ? "Model" : "Tier" }
}

struct UsageBreakdownTable: View {
    let tally: TokenTally
    let rate: ExchangeRate
    let scale: CGFloat
    var billing: DailyBilling? = nil
    var pricing: PricingProvenance = ModelPriceBook.provenance
    @AppStorage(TodayUsageGrouping.storageKey) private var grouping: TodayUsageGrouping = .model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Namespace private var selection

    private struct Row: Identifiable {
        let id: String
        let name: String
        let color: Color
        let subtotal: UsageSubtotal?
    }
    private struct Entry: Identifiable {
        let row: Row
        let tokens: String
        let plan: UsagePrice?
        let api: UsagePrice?
        var id: String { row.id }
    }

    /// All rows, including the pinned headings, use the same measured columns.
    private struct Widths {
        let tokens, plan, api: CGFloat
        init(rows: [Entry], width: CGFloat, scale: CGFloat, split: Bool) {
            let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5 * scale, weight: .medium)
            func measure(_ text: String) -> CGFloat {
                ceil((text as NSString).size(withAttributes: [.font: font]).width) + 2 * scale
            }
            func widest(_ prices: [UsagePrice]) -> CGFloat {
                prices.map { measure($0.value) + ($0.partial ? 20 * scale : 0) }.max() ?? 0
            }
            let desired = [
                max(52 * scale, rows.map { measure($0.tokens) }.max() ?? 0),
                split ? max(44 * scale, widest(rows.compactMap(\.plan))) : 0,
                max((split ? 44 : 68) * scale, widest(rows.compactMap(\.api)))
            ]
            // Reserve space for the model name, switching controls, gutters and margins.
            let room = max(0, width - (94 + 10 + (split ? 3 : 2) * 6) * scale)
            let sizes = UsageColumns.widths(ideal: desired, available: room, gap: 0)
            tokens = sizes[0]; plan = sizes[1]; api = sizes[2]
        }
    }

    private func entry(_ row: Row) -> Entry {
        func price(_ source: TokenTally) -> UsagePrice? {
            let item = grouping == .model ? source.modelBreakdown[row.id] : source.serviceTiers[row.id]
            return item.map { UsagePrice($0, rate: rate) }
        }
        return Entry(row: row, tokens: row.subtotal.map { UsageFormatting.exactTokens($0.totalTokens) } ?? "—",
                     plan: billing.flatMap { price($0.subscription) },
                     api: billing == nil ? row.subtotal.map { UsagePrice($0, rate: rate) } : billing.flatMap { price($0.api) })
    }

    var body: some View {
        let rows = (grouping == .model ? modelRows : tierRows).map(entry)
        GeometryReader { proxy in
            let widths = Widths(rows: rows, width: proxy.size.width, scale: scale, split: billing != nil)
            VStack(spacing: 2 * scale) {
                tableHeader(widths)
                if rows.count > 4 {
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 2 * scale) {
                            ForEach(rows) { item in
                                usageRow(item, widths).frame(height: 21 * scale)
                            }
                        }
                    }
                    .overlay(alignment: .trailing) {
                        Color.clear
                            .frame(width: NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle))
                            .receivesPanelClicks()
                            .allowsHitTesting(false)
                    }
                } else {
                    ForEach(rows) { item in
                        usageRow(item, widths).frame(maxHeight: .infinity)
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.19), value: grouping)
        }
    }

    private func tableHeader(_ widths: Widths) -> some View {
        HStack(spacing: 6 * scale) {
            HStack(spacing: 0) {
                ForEach(TodayUsageGrouping.allCases, id: \.self) { option in
                    groupingButton(option)
                }
            }
            .padding(1.5 * scale)
            .insetSurface(in: Capsule())
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("Token").frame(width: widths.tokens, alignment: .trailing)
            if billing != nil { Text("Plan").frame(width: widths.plan, alignment: .trailing) }
            Text(billing == nil ? "Est. CNY" : "API").frame(width: widths.api, alignment: .trailing)
        }
        .padding(.horizontal, 5 * scale)
        .font(.system(size: 10 * scale, weight: .medium))
        .foregroundStyle(Palette.secondary)
    }

    private func groupingButton(_ option: TodayUsageGrouping) -> some View {
        let selected = grouping == option
        return Button {
            grouping = option
        } label: {
            Text(option.label)
                .font(.system(size: 10 * scale, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Palette.primary : Palette.secondary)
                .padding(.horizontal, 7 * scale)
                .frame(height: 18 * scale)
                .segmentHighlight(selected, in: selection)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).receivesPanelClicks()
        .accessibilityLabel("Group by \(option.label)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("View today’s tokens and CNY estimates by \(option.label)")
    }

    private var modelRows: [Row] {
        let models = tally.modelBreakdown
        let missing: UsageSubtotal? = models[TokenTally.unattributedModelID] == nil ? UsageSubtotal() : nil
        let featured = [("gpt-6.3-astra", "GPT-6.3 Astra", Palette.aqua), ("gpt-6.2-sol", "GPT-6.2 Sol", Palette.accent),
                        ("gpt-6.2-astra", "GPT-6.2 Astra", Color(red: 0.74, green: 0.70, blue: 1))]
        var rows = featured.map { id, name, color in
            Row(id: id, name: name, color: color, subtotal: models[id] ?? missing)
        }
        let otherIDs = Set(models.keys).subtracting(featured.map(\.0))
        for id in otherIDs.sorted() {
            let unknown = id == TokenTally.unattributedModelID
            let name = unknown ? "Unknown model" : Self.modelName(id)
            rows.append(Row(id: id, name: name,
                            color: unknown || (models[id]?.unpricedTokens ?? 0) > 0 ? Palette.warning : Palette.standard,
                            subtotal: models[id]))
        }
        // Keep prior order inside each group while surfacing real usage before empty slots.
        return rows.filter { ($0.subtotal?.requests ?? 0) > 0 } + rows.filter { ($0.subtotal?.requests ?? 0) == 0 }
    }

    static func modelName(_ id: String) -> String {
        if id == ModelPriceBook.autoReviewModelID { return "Auto-review" }
        let parts = id.split(separator: "-")
        if parts.count >= 2, parts[0] == "gpt", parts[1].first?.isNumber == true {
            return (["GPT-" + parts[1]] + parts.dropFirst(2).map { $0.capitalized }).joined(separator: " ")
        }
        return id
    }

    private var tierRows: [Row] {
        let modes: [(OpenAIServiceTier, String, Color)] = [
            (.standard, "Standard", Palette.standard), (.fast, "Fast", Palette.fast),
            (.ultrafast, "Ultra Fast", Palette.accent)
        ] + (tally.tier(.unknown).requests > 0 ? [(.unknown, "Unknown tier", Palette.warning)] : [])
        return modes.map { tier, name, color in
            Row(id: tier.rawValue, name: name, color: color, subtotal: tally.tier(tier))
        }
    }

    private func priceCell(_ price: UsagePrice?, width: CGFloat) -> some View {
        let value = price?.value ?? "—"
        var line = AttributedString()
        if price?.partial == true {
            var qualifier = AttributedString("Partial ")
            qualifier.font = .system(size: 9.5 * scale, weight: .medium)
            qualifier.foregroundColor = Palette.warning
            line += qualifier
        }
        line += AttributedString(value)
        return Text(line)
            .foregroundStyle(value == "Unpriced" ? Palette.warning : (price == nil ? Palette.muted : Palette.primary))
            .allowsTightening(true)
            .lineLimit(1).minimumScaleFactor(0.18)
            .frame(width: width, alignment: .trailing)
    }

    private func usageRow(_ item: Entry, _ widths: Widths) -> some View {
        let row = item.row
        let active = (row.subtotal?.requests ?? 0) > 0
        let tokens = item.tokens
        let api = item.api?.spoken ?? "—"
        let subscription = billing == nil ? nil : (item.plan?.spoken ?? "—")
        var help = row.subtotal.map { "\(row.name) · \($0.requests) requests, \($0.assumedRequests) using estimated tiers" } ?? "Some requests lack a model ID."
        if row.id == ModelPriceBook.autoReviewModelID { help += "\nModel ID · \(row.id)" }
        if let review = row.subtotal?.freeAutoReviews { help += "\n" + UsagePrice.reviewHelp(review) }
        if grouping == .tier, row.id == OpenAIServiceTier.unknown.rawValue, let billing {
            help += "\n\(billing.api.unknownTierRequests) API requests have an unknown tier. These use Standard pricing. Reported tiers take precedence."
        }
        if grouping == .model, let p = pricing.rates[row.id] {
            let r = p.standard
            if let multipliers = pricing.includedSpeeds?[row.id] {
                let labels = [multipliers.fast.map { "Fast \($0.formatted())×" },
                              multipliers.ultrafast.map { "Ultrafast \($0.formatted())×" }].compactMap { $0 }
                if !labels.isEmpty { help += "\nPlan multiplier relative to Standard · " + labels.joined(separator: " · ") }
            }
            help += "\nStandard short context · USD per million tokens\nInput \(r.input.formatted()) · Cache read \(r.cachedInput?.formatted() ?? "—") · Output \(r.output.formatted())"
            if let a = r.cacheWrite, let b = r.cacheWriteLong { help += "\nCache write · 30 min \(a.formatted()) · 12 h \(b.formatted())" }
            if let fast = p.fast { help += "\nFast input \(fast.input.formatted()) · Output \(fast.output.formatted())" }
            if let ultra = p.ultrafast { help += "\nUltrafast input \(ultra.input.formatted()) · Output \(ultra.output.formatted())" }
        }
        if let unpriced = row.subtotal?.unpricedTokens, unpriced > 0 {
            help += "\n\(UsageFormatting.exactTokens(unpriced)) tokens lack prices and are excluded from this estimate."
        }
        return HStack(spacing: 6 * scale) {
            HStack(spacing: 5 * scale) {
                Circle().fill(active ? row.color : Palette.muted.opacity(0.4))
                    .frame(width: 4.5 * scale, height: 4.5 * scale)
                    .accessibilityHidden(true)
                Text(row.name).fontWeight(active ? .semibold : .medium).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(tokens).minimumScaleFactor(0.35).frame(width: widths.tokens, alignment: .trailing)
            if billing != nil { priceCell(item.plan, width: widths.plan) }
            priceCell(item.api, width: widths.api)
        }
        .font(.system(size: 11.5 * scale, weight: active ? .medium : .regular, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(active ? Palette.primary : (contrast == .increased ? Palette.secondary : Palette.muted))
        .padding(.horizontal, 5 * scale)
        .frame(maxHeight: .infinity)
        .background {
            if active {
                RoundedRectangle(cornerRadius: 6 * scale, style: .continuous)
                    .fill(row.color.opacity(0.065))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.name), \(tokens) Token, \(subscription.map { "Plan value \($0), API estimate" } ?? "Est. CNY") \(api)")
        .help(help)
    }
}
