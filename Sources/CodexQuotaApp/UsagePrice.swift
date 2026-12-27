import CodexQuotaCore
import SwiftUI

/// The coverage qualifier belongs to the label. It must never consume space needed by a digit.
struct UsagePrice: Equatable {
    let value: String
    let partial: Bool
    var spoken: String { partial ? "Partial " + value : value }

    init(usd: Double, unpricedTokens: Int64, rate: ExchangeRate, freeReviewsOnly: Bool = false) {
        partial = unpricedTokens > 0 && usd > 0
        if unpricedTokens > 0 && usd == 0 {
            value = "Unpriced"
        } else if freeReviewsOnly && usd == 0 {
            value = "Free ¥0"
        } else {
            let yuan = usd * rate.usdToCNY
            value = (yuan >= 0.01 ? "≈" : "") + TokenFormatting.yuan(yuan)
        }
    }

    init(_ tally: TokenTally, rate: ExchangeRate) {
        self.init(usd: tally.usd, unpricedTokens: tally.unpricedTokens, rate: rate,
                  freeReviewsOnly: tally.requests > 0 && tally.freeAutoReviews?.requests == tally.requests)
    }

    init(_ subtotal: UsageSubtotal, rate: ExchangeRate) {
        self.init(usd: subtotal.usd, unpricedTokens: subtotal.unpricedTokens, rate: rate,
                  freeReviewsOnly: subtotal.requests > 0 && subtotal.freeAutoReviews?.requests == subtotal.requests)
    }

    static func reviewHelp(_ review: FreeReviewUsage) -> String {
        "ChatGPT automatic safety review · \(review.requests) calls and \(UsageFormatting.exactTokens(review.totalTokens)) tokens. Included in usage, free of charge and excluded from plan quota."
    }

    static func coverageHelp(_ tally: TokenTally) -> String {
        guard tally.unpricedTokens > 0 else { return "" }
        let models = tally.modelBreakdown.filter { $0.value.unpricedTokens > 0 }
            .keys.sorted().map { $0 == TokenTally.unattributedModelID ? "Unknown model" : $0 }
        return "Only priced usage is shown. Unpriced tokens for \(models.joined(separator: ", ")) · \(UsageFormatting.exactTokens(tally.unpricedTokens))."
    }
}

/// Size columns from the actual labels and values. A short API value leaves space for the
/// plan amount. If all values are long, share compression instead of sacrificing the last cell.
struct UsageColumns: Layout {
    var gap: CGFloat

    static func widths(ideal: [CGFloat], available: CGFloat, gap: CGFloat) -> [CGFloat] {
        let content = max(0, available - gap * CGFloat(max(0, ideal.count - 1)))
        let total = ideal.reduce(0, +)
        guard total > content, total > 0 else { return ideal }
        return ideal.map { $0 * content / total }
    }

    private func ideal(_ subviews: Subviews) -> [CGFloat] {
        subviews.map { ceil($0.sizeThatFits(.unspecified).width) + 1 }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = ideal(subviews)
        let width = proposal.width ?? natural.reduce(0, +) + gap * CGFloat(max(0, subviews.count - 1))
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = Self.widths(ideal: ideal(subviews), available: bounds.width, gap: gap)
        let spacing = (bounds.width - widths.reduce(0, +)) / CGFloat(max(1, widths.count - 1))
        var x = bounds.minX
        for (index, view) in subviews.enumerated() {
            let width = widths[index]
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

struct UsageSummary: View {
    let tally: TokenTally?
    let billing: DailyBilling?
    let rate: ExchangeRate
    let scale: CGFloat
    let exact: Bool
    let tokenHelp: String
    let apiHelp: String
    var pricingHelp: String = ""

    var body: some View {
        UsageColumns(gap: (exact ? 9 : 13) * scale) {
            let tokens = tally.map { exact ? UsageFormatting.exactTokens($0.totalTokens) : QuotaUI.tokens($0.totalTokens) }
            metric("Tokens today", value: tokens ?? "—", alignment: .leading)
                .help(tokenHelp)
            if let billing {
                let plan = billing.subscription
                let price = UsagePrice(plan, rate: rate)
                metric("Plan", value: price.value, partial: price.partial, alignment: .leading)
                    .help(["Plan value in CNY uses the Standard baseline and the plan’s tier multipliers.", pricingHelp,
                           plan.freeAutoReviews.map(UsagePrice.reviewHelp) ?? "",
                           UsagePrice.coverageHelp(plan)].filter { !$0.isEmpty }.joined(separator: "\n"))
                let api = UsagePrice(billing.api, rate: rate)
                metric("API", value: api.value, partial: api.partial, alignment: .trailing)
                    .help(apiHelp)
            } else {
                let price = tally.map { UsagePrice($0, rate: rate) }
                metric("API value", value: price?.value ?? "—", partial: price?.partial ?? false, alignment: .trailing)
                    .help(tally.map { UsageFormatting.dollars($0) } ?? "Waiting for usage")
            }
        }
        .lineLimit(1)
    }

    private func metric(_ label: String, value: String, partial: Bool = false, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 3 * scale) {
            HStack(spacing: 4 * scale) {
                Text(label).foregroundStyle(Palette.secondary)
                if partial {
                    Text("Partial")
                        .font(.system(size: 9 * scale, weight: .medium))
                        .foregroundStyle(Palette.warning)
                        .padding(.horizontal, 3.5 * scale)
                        .background(Palette.warning.opacity(0.12), in: Capsule())
                }
            }
            .font(.system(size: 10.5 * scale, weight: .medium))
            .minimumScaleFactor(0.6)
            Text(verbatim: value)
                .font(.system(size: (exact ? 16 : 18) * scale, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(value == "Unpriced" ? Palette.warning : Palette.primary)
                .allowsTightening(true)
                .minimumScaleFactor(0.18)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(partial ? "Partial " : "")\(value)")
    }
}
