import SwiftUI

struct GPUMetricsDetailView: View {
    var metrics: GPUMetrics
    var history: [Double] = []
    /// On the phone's Host Telemetry page the detail already stands on a panel.
    @Environment(\.metricsDetailIsEmbedded) private var isEmbedded
    private let accent = Color.purple

    /// With several cards the dial and the history show their average.
    var historyTitle: String { metrics.cards.isEmpty ? "RECENT LOAD" : "AVERAGE LOAD" }

    /// What a figure of the machine is called: one card's own, or all cards'.
    var temperatureLabel: String { metrics.cards.isEmpty ? "GPU temperature" : "Hottest card" }
    var powerLabel: String { metrics.cards.isEmpty ? "GPU power" : "Total GPU power" }
    var memoryUsedLabel: String { metrics.cards.isEmpty ? "VRAM used" : "Total VRAM used" }
    var memoryCapacityLabel: String { metrics.cards.isEmpty ? "VRAM capacity" : "Total VRAM capacity" }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            MetricsDetailHeader(
                title: "GPU", symbol: "display",
                value: metrics.hasUtilization ? CPUMetrics.formatPercent(metrics.usagePercent) : "—",
                subtitle: metrics.modelName.isEmpty ? "No GPU reported" : metrics.modelName,
                color: accent, showsValue: false)
            HStack(spacing: 16) {
                MetricsLoadGauge(percent: metrics.hasUtilization ? metrics.usagePercent : nil,
                                 color: accent, symbol: "square.stack.3d.up")
                MetricsHistoryView(values: history, color: accent, title: historyTitle)
            }
            if !metrics.hasUtilization {
                Text("GPU utilization unavailable from this host service.")
                    .font(HerdrTheme.mono(.caption2))
                    .foregroundStyle(HerdrTheme.subtext)
            }
            if !metrics.cards.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    MetricsSectionTitle(title: "GRAPHICS CARDS", detail: "\(metrics.cards.count)")
                    // By position: a host that numbered two cards alike still lists both.
                    ForEach(Array(metrics.cards.enumerated()), id: \.offset) { _, card in
                        cardPanel(card)
                    }
                }
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 12) {
                MetricsStat(label: temperatureLabel,
                            value: metrics.temperature > 0 ? String(format: "%.0f°C", metrics.temperature) : "Unavailable")
                if metrics.cores > 0 {
                    MetricsStat(label: "GPU cores", value: "\(metrics.cores)")
                }
                if let power = metrics.formattedPower {
                    MetricsStat(label: powerLabel, value: power, color: accent)
                }
                if metrics.memoryTotal > 0 {
                    MetricsStat(label: memoryUsedLabel, value: String(format: "%.2f GiB", metrics.memoryUsed / 1024))
                    MetricsStat(label: memoryCapacityLabel, value: String(format: "%.2f GiB", metrics.memoryTotal / 1024))
                } else if metrics.memoryUsed > 0 {
                    MetricsStat(label: "GPU memory used", value: String(format: "%.0f MiB", metrics.memoryUsed))
                }
            }
            if metrics.memoryTotal > 0 {
                VStack(alignment: .leading, spacing: 10) {
                    MetricsSectionTitle(title: "VIDEO MEMORY",
                                        detail: CPUMetrics.formatPercent(100 * metrics.memoryUsed / metrics.memoryTotal))
                    HStack(spacing: 12) {
                        MetricsLiquidGauge(percent: 100 * metrics.memoryUsed / metrics.memoryTotal,
                                           color: accent, symbol: "memorychip", compact: true)
                        MetricsStat(label: "VRAM free", value: String(format: "%.2f GiB",
                            max(0, metrics.memoryTotal - metrics.memoryUsed) / 1024), color: accent)
                    }
                }
            }
        }
        .padding(20)
        .metricsPopoverBody(width: MetricsPopoverMetrics.detailWidth)
    }

    /// One card of a host that has several: its number, name and own figures.
    private func cardPanel(_ card: GPUDevice) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("GPU \(card.index)")
                        .font(HerdrTheme.mono(.caption2, weight: .bold))
                        .foregroundStyle(accent)
                    Text(card.modelName.isEmpty ? "Unnamed card" : card.modelName)
                        .font(HerdrTheme.mono(.caption, weight: .semibold))
                        .foregroundStyle(HerdrTheme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Text(card.formattedLoad)
                    .font(HerdrTheme.mono(.subheadline, weight: .bold))
                    .foregroundStyle(HerdrTheme.text)
                    .monospacedDigit()
                    .fixedSize()
            }
            MetricsUsageTrack(percent: card.utilizationAvailable ? card.usagePercent : 0, color: accent)
            // A grid, so the three figures stand under each other from card to card.
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 3) {
                GridRow {
                    Text("Temperature")
                    Text("Power")
                    Text("VRAM")
                }
                .foregroundStyle(HerdrTheme.subtext)
                GridRow {
                    Text(card.formattedTemperature)
                    Text(card.formattedPower)
                    Text(card.formattedMemory)
                }
                .foregroundStyle(HerdrTheme.text)
                .monospacedDigit()
            }
            .font(HerdrTheme.mono(.caption2))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isEmbedded ? HerdrTheme.background : HerdrTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("metrics.gpu.card.\(card.index)")
    }
}

#Preview {
    GPUMetricsDetailView(
        metrics: GPUMetrics(
            usagePercent: 50, modelName: "2 × NVIDIA GeForce RTX 5060 Ti", temperature: 71,
            memoryUsed: 13312, memoryTotal: 32622, utilizationAvailable: true, powerWatts: 158.75,
            devices: [
                GPUDevice(index: 0, modelName: "NVIDIA GeForce RTX 5060 Ti", usagePercent: 10,
                          utilizationAvailable: true, temperature: 38, memoryUsed: 1024,
                          memoryTotal: 16311, powerWatts: 7.5),
                GPUDevice(index: 1, modelName: "NVIDIA GeForce RTX 5060 Ti", usagePercent: 90,
                          utilizationAvailable: true, temperature: 71, memoryUsed: 12288,
                          memoryTotal: 16311, powerWatts: 151.25),
            ]),
        history: [20, 35, 50])
}
