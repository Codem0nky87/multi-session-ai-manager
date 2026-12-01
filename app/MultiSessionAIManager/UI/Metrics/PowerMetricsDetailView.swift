import SwiftUI

struct PowerMetricsDetailView: View {
    var metrics: PowerMetrics
    var history: [Double] = []
    /// Whether the host would report its CPU's draw after an administrator's
    /// approval. Nil leaves the detail without the offer.
    var access: PowerAccessModel? = nil
    @State private var showingPsuInfo = false
    @State private var approval: InteractiveCommandSession?
    private let accent = Color.yellow

    static var psuInfoTitle: String { PowerMetricsPsuInfoView.title }
    static var psuInfoFormula: String { PowerMetricsPsuInfoView.formula }
    static var psuInfoExplanation: String { PowerMetricsPsuInfoView.explanation }

    var psuCeiling: Double {
        metrics.effectivePsuWatts
    }

    var peakWatts: Double? {
        let finiteHistory = history.filter(\.isFinite)
        let candidates = finiteHistory + [metrics.totalWatts].compactMap { $0?.isFinite == true ? $0 : nil }
        guard let maxVal = candidates.max(), maxVal > 0 else { return nil }
        return maxVal
    }

    var powerPercent: Double? {
        guard let total = metrics.totalWatts, total.isFinite, total >= 0 else { return nil }
        return min(100.0, max(0.0, (total / psuCeiling) * 100.0))
    }

    var otherWatts: Double? {
        guard let total = metrics.totalWatts,
              (metrics.cpuWatts != nil || metrics.gpuWatts != nil) else {
            return nil
        }
        return max(0, total - (metrics.cpuWatts ?? 0) - (metrics.gpuWatts ?? 0))
    }

    /// The command that asks an administrator to allow the CPU's power reading:
    /// only while the host reports none and says an approval would change that.
    var approvalCommand: String? {
        metrics.cpuWatts == nil ? access?.approvalCommand : nil
    }

    private var subtitleText: String {
        guard let total = metrics.totalWatts, total.isFinite, total >= 0 else {
            return "Total system power draw"
        }
        if let peak = peakWatts, peak > total {
            return "\(metrics.formattedTotalWatts) draw · \(PowerMetrics.formatWatts(peak)) peak"
        } else {
            return "\(metrics.formattedTotalWatts) total system draw"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            MetricsDetailHeader(
                title: "POWER",
                symbol: "bolt.fill",
                value: metrics.formattedTotalWatts,
                subtitle: subtitleText,
                color: accent,
                showsValue: true
            )

            HStack(spacing: 16) {
                MetricsLiquidGauge(
                    percent: powerPercent,
                    color: accent,
                    symbol: "bolt.fill",
                    displayValue: metrics.formattedTotalWatts,
                    caption: "of " + PowerMetrics.formatWatts(psuCeiling)
                )
                MetricsHistoryView(values: history, color: accent, title: "RECENT DRAW")
            }

            if !metrics.hasPower {
                Text("Power telemetry unavailable from this host service.")
                    .font(HerdrTheme.mono(.caption2))
                    .foregroundStyle(HerdrTheme.subtext)
            }

            if let access, let command = approvalCommand {
                VStack(alignment: .leading, spacing: 6) {
                    Text("CPU draw needs an administrator's approval on this Mac. You enter the Mac's password once, and it allows only this reading.")
                        .font(HerdrTheme.mono(.caption2))
                        .foregroundStyle(HerdrTheme.subtext)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        approval = InteractiveCommandSession(connection: access.connection, command: command)
                    } label: {
                        Label("Allow CPU power reading", systemImage: "lock.open")
                            .font(HerdrTheme.mono(.caption, weight: .semibold))
                            .foregroundStyle(accent)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("metrics.power.allow")
                }
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 12) {
                MetricsStat(
                    label: "CPU draw",
                    value: metrics.cpuWatts.map { PowerMetrics.formatWatts($0) } ?? "—"
                )
                MetricsStat(
                    label: "GPU draw",
                    value: metrics.gpuWatts.map { PowerMetrics.formatWatts($0) } ?? "—"
                )
                if let cpuTdp = metrics.cpuTdpWatts {
                    MetricsStat(
                        label: "CPU TDP",
                        value: PowerMetrics.formatWatts(cpuTdp)
                    )
                }
                if let gpuTdp = metrics.gpuTdpWatts {
                    MetricsStat(
                        label: "GPU TDP",
                        value: PowerMetrics.formatWatts(gpuTdp)
                    )
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Text("PSU capacity")
                            .font(HerdrTheme.mono(.caption2))
                            .foregroundStyle(HerdrTheme.subtext)
                        Button {
                            showingPsuInfo = true
                        } label: {
                            Image(systemName: "info.circle")
                                .font(HerdrTheme.mono(.caption2))
                                .foregroundStyle(HerdrTheme.subtext)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Recommended PSU info")
                        .popover(isPresented: $showingPsuInfo) {
                            PowerMetricsPsuInfoView(source: metrics.psuSource)
                        }
                    }
                    Text(PowerMetrics.formatWatts(psuCeiling))
                        .font(HerdrTheme.mono(.subheadline, weight: .semibold))
                        .foregroundStyle(HerdrTheme.text)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                if let otherWatts {
                    MetricsStat(
                        label: "Board / other",
                        value: PowerMetrics.formatWatts(otherWatts)
                    )
                }
                if let peakWatts {
                    MetricsStat(
                        label: "Peak draw",
                        value: PowerMetrics.formatWatts(peakWatts)
                    )
                }
                MetricsStat(
                    label: "Source",
                    value: metrics.source ?? "—"
                )
            }
        }
        .padding(20)
        .metricsPopoverBody(width: MetricsPopoverMetrics.detailWidth)
        // Asked only where it could matter: a host that reports its CPU's draw
        // has nothing to approve.
        .task {
            if metrics.cpuWatts == nil { await access?.refresh() }
        }
        .sheet(item: Binding(
            get: { approval.map { InteractiveCommandBox(session: $0) } },
            set: { if $0 == nil { approval = nil } }
        ), onDismiss: {
            // Closed by Done or by a swipe: either way the host may allow it now.
            Task { await access?.refresh() }
        }) { box in
            InteractiveCommandSheet(session: box.session, title: "Allow CPU power reading") {
                approval = nil
            }
        }
    }
}

struct PowerMetricsPsuInfoView: View {
    static let title = "Recommended PSU Capacity"
    static let formula = "(CPU TDP + GPU TDP + 80W) × 1.4"
    static let explanation = "Because standard power supplies do not expose digital sensors over system buses, this capacity ceiling is estimated as:\n(CPU TDP + GPU TDP + 80W) × 1.4\nrounded up to standard PSU sizes (e.g. 650W, 750W, 850W, 1000W) to accommodate transient spikes and motherboard/drive draw."

    static let knownTitle = "Power Supply Capacity"
    static let systemExplanation = "The maker's own figure for this machine's power supply: what it can deliver continuously. Nothing is estimated."
    static let adapterExplanation = "The rating of the power adapter this laptop is plugged into, or was last plugged into, as the laptop reports it."

    /// Where the host says the figure is from; see `PowerMetrics.psuSource`.
    var source: String? = nil

    private let accent = Color.yellow

    /// What to say about a figure that was not worked out with the formula.
    /// Nil for an estimate, and for a host service too old to say.
    static func knownExplanation(for source: String?) -> String? {
        switch source {
        case "system": return systemExplanation
        case "adapter": return adapterExplanation
        default: return nil
        }
    }

    var body: some View {
        let known = Self.knownExplanation(for: source)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(accent)
                Text(known == nil ? Self.title : Self.knownTitle)
                    .font(HerdrTheme.mono(.caption, weight: .bold))
                    .foregroundStyle(HerdrTheme.text)
            }

            if known == nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("ESTIMATED CEILING")
                        .font(HerdrTheme.mono(.caption2, weight: .bold))
                        .foregroundStyle(HerdrTheme.subtext)
                        .tracking(1)
                    Text(Self.formula)
                        .font(HerdrTheme.mono(.caption, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(HerdrTheme.panel, in: RoundedRectangle(cornerRadius: 6))
                }
            }

            Text(known ?? Self.explanation)
                .font(HerdrTheme.mono(.caption2))
                .foregroundStyle(HerdrTheme.subtext)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 280)
        .background(HerdrTheme.background)
        .presentationCompactAdaptation(.popover)
    }
}

#Preview {
    PowerMetricsDetailView(
        metrics: PowerMetrics(
            totalWatts: 65.4,
            cpuWatts: 25.1,
            gpuWatts: 18.2,
            source: "rapl+nvml"
        ),
        history: [45.0, 52.0, 65.4]
    )
}
