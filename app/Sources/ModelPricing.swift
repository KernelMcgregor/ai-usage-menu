import Foundation

/// Anthropic API list prices in US dollars per million tokens, used only to estimate what your
/// Claude Code tokens would have cost on the API. A plan subscription is not billed this way.
/// Prices as published for the Claude API (first-party), checked 2026-12-02.
struct ModelPricing: Equatable, Sendable {
    let input: Double
    let output: Double
    let cacheRead: Double
    let cacheWrite5m: Double
    let cacheWrite1h: Double

    /// The standard cache multipliers: writes at 1.25× (5 minutes) or 2× (1 hour) input, reads at 0.1×.
    init(input: Double, output: Double, cacheRead: Double? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead ?? input * 0.1
        self.cacheWrite5m = input * 1.25
        self.cacheWrite1h = input * 2
    }

    /// Model id prefixes, most specific first, so "claude-opus-5-5" never matches "claude-opus-5".
    static let table: [(prefix: String, pricing: ModelPricing)] = [
        ("claude-fable-5-1", .init(input: 10, output: 50, cacheRead: 0.25)),
        ("claude-mythos-5-1", .init(input: 10, output: 50, cacheRead: 0.25)),
        ("claude-fable-5", .init(input: 10, output: 50)),
        ("claude-mythos-5", .init(input: 10, output: 50)),
        ("claude-opus-5-5", .init(input: 4, output: 20, cacheRead: 0.20)),
        ("claude-opus-5", .init(input: 5, output: 25)),
        ("claude-opus-4-8", .init(input: 5, output: 25)),
        ("claude-opus-4-7", .init(input: 5, output: 25)),
        ("claude-opus-4-6", .init(input: 5, output: 25)),
        ("claude-opus-4-5", .init(input: 5, output: 25)),
        ("claude-opus-4", .init(input: 15, output: 75)),
        ("claude-sonnet-5", .init(input: 2, output: 10)),
        ("claude-sonnet-4", .init(input: 3, output: 15)),
        ("claude-haiku-4-5", .init(input: 1, output: 5)),
        ("claude-3-5-haiku", .init(input: 0.8, output: 4)),
    ]

    /// Pricing for a model id as Claude Code logs it, or nil for a model with no known price.
    static func forModel(_ model: String) -> ModelPricing? {
        table.first { model.hasPrefix($0.prefix) }?.pricing
    }

    /// Estimated cost in dollars.
    func cost(_ counts: TokenCounts) -> Double {
        let hourWrites = min(counts.cacheWriteHour, counts.cacheWrite)
        let minuteWrites = counts.cacheWrite - hourWrites
        let dollars = Double(counts.input) * input
            + Double(counts.output) * output
            + Double(counts.cacheRead) * cacheRead
            + Double(minuteWrites) * cacheWrite5m
            + Double(hourWrites) * cacheWrite1h
        return dollars / 1_000_000
    }
}
