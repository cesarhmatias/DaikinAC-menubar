import SwiftUI
import Charts

struct EnergyPanel: View {
    @ObservedObject var store: ACStore
    @State private var period: EnergyPeriod = .month
    private let accent = Theme.homeAccent

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let energy = store.energy {
                HStack(spacing: 6) {
                    ForEach(EnergyPeriod.allCases, id: \.self) { option in
                        periodButton(option, energy: energy)
                    }
                }
                breakdown(energy)
                if !energy.total.monthDays.isEmpty { dailyChart(energy.total) }
            }

            if store.syncingEnergy || store.energy == nil {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Syncing meter readings…") }
            } else if let date = store.energy?.oldestSync {
                Text("\(store.things.count > 1 ? "Oldest sync" : "Synced") \(date.formatted(date: .abbreviated, time: .shortened)) · 6 h interval")
                    .font(.system(size: 10)).foregroundStyle(Theme.mutedInk)
            }
            Text("Daikin estimates usage from meter readings. At a flat rate per kWh, each AC’s percentage also shows its share of the cost.")
                .font(.system(size: 10)).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: store.things.map(\.id), initial: true) { _, _ in Task { await store.loadEnergy() } }
        .onChange(of: store.panelVisible) { _, visible in if visible { Task { await store.loadEnergy() } } }
    }

    private func title(_ period: EnergyPeriod, week: Int) -> String {
        switch period {
        case .today: return "Today"
        case .week: return "Week \(week)"
        case .month: return "This month"
        }
    }

    private func periodButton(_ option: EnergyPeriod, energy: HouseholdEnergy) -> some View {
        let selected = period == option
        let label = title(option, week: energy.total.weekNumber)
        let count = energy.coverage(for: option)
        let partial = count > 0 && count < store.things.count
        return Button { period = option } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Text(label.uppercased()).tracking(0.6)
                    if partial { Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warning) }
                }.font(.system(size: 9, weight: .bold))
                Text(kwh(energy.total.value(for: option)))
                    .font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.65)
            }
            .padding(.horizontal, 9).frame(maxWidth: .infinity, alignment: .leading).frame(height: 58)
            .contentShape(Rectangle())
        }.buttonStyle(PanelButton(selected: selected, accent: accent))
            .overlay(RoundedRectangle(cornerRadius: Theme.buttonRadius).strokeBorder(selected ? accent.opacity(0.45) : .clear))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help("Total for \(label.lowercased()) · \(count) of \(store.things.count) ACs reporting")
    }

    private func breakdown(_ energy: HouseholdEnergy) -> some View {
        let count = energy.coverage(for: period)
        let total = energy.total.value(for: period)
        return PanelCard {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text("Usage by AC").fontWeight(.semibold)
                    Spacer()
                    Text(title(period, week: energy.total.weekNumber)).foregroundStyle(Theme.mutedInk)
                }
                if count < store.things.count {
                    Label(count == 0 ? "No readings to compare yet." : "Partial total · \(count) of \(store.things.count) ACs reporting",
                          systemImage: "info.circle")
                        .font(.system(size: 11)).foregroundStyle(count == 0 ? Theme.mutedInk : Theme.warning)
                }
                ForEach(store.things) { thing in
                    unitRow(thing, usage: energy.units[thing.id]?.value(for: period), total: total)
                }
            }
        }
    }

    private func unitRow(_ thing: Thing, usage: Double?, total: Double?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(thing.name).lineLimit(1).help(thing.name)
                Spacer(minLength: 2)
                if let usage, let total, total > 0 {
                    Text((usage / total).formatted(.percent.precision(.fractionLength(0))))
                        .font(.system(size: 11)).foregroundStyle(Theme.mutedInk)
                }
                Text(usage == nil ? "No data" : kwh(usage))
                    .fontWeight(.semibold).foregroundStyle(usage == nil ? Theme.mutedInk : Theme.ink)
            }.monospacedDigit()
            if let usage, let total, total > 0 {
                Capsule().fill(Theme.buttonPressedFill).frame(height: 5)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            Capsule().fill(accent.gradient).frame(width: geo.size.width * min(1, usage / total))
                        }
                    }.accessibilityHidden(true)
            }
            if let error = store.energyErrors[thing.id] {
                Text(usage == nil ? "Sync failed. \(error)" : "Sync failed. Showing saved readings. \(error)")
                    .font(.system(size: 10)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            } else if store.energy?.metersWithoutReadings.contains(thing.id) == true,
                      let version = store.health[thing.id]?.version, Energy.mayNeedFirmwareUpdate(version) {
                Label("Firmware \(version) may not support energy readings. Update to 1.0.4.2 or later in the Daikin Smart AC app.",
                      systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func dailyChart(_ total: EnergySummary) -> some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Daily total this month").fontWeight(.semibold)
                    Spacer()
                    Text("kWh").font(.system(size: 10)).foregroundStyle(Theme.mutedInk)
                }
                Chart(total.monthDays, id: \.day) { entry in
                    BarMark(x: .value("Day", Int(entry.day.suffix(2)) ?? 0), y: .value("kWh", entry.kwh))
                        .foregroundStyle(accent.gradient).cornerRadius(2)
                }
                .chartXScale(domain: 0...32)
                .chartXAxis { AxisMarks(values: [1, 8, 15, 22, 29]) { AxisValueLabel().font(.system(size: 9)) } }
                .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine().foregroundStyle(Theme.cardBorder)
                    AxisValueLabel().font(.system(size: 9))
                } }
                .frame(height: 110)
                HStack(spacing: 6) {
                    ForEach(1...5, id: \.self) { week in
                        VStack(spacing: 3) {
                            Text("W\(week)").font(.system(size: 9, weight: .bold))
                                .foregroundStyle(week == total.weekNumber ? accent : Theme.mutedInk)
                            Text(total.weeks[week].map { String(format: "%.1f", $0) } ?? "—")
                                .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        }.frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private func kwh(_ value: Double?) -> String {
        value.map { String(format: "%.1f kWh", $0) } ?? "— kWh"
    }
}
