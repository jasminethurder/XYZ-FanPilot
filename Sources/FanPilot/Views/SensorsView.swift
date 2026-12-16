import SwiftUI
import SMCKit

struct SensorsView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var query = ""
    @ViewState private var groupFilter: SensorGroup?

    private var filtered: [SensorDescriptor] {
        model.catalog.sensors.filter { s in
            (groupFilter == nil || s.group == groupFilter) &&
            (query.isEmpty || s.name.localizedCaseInsensitiveContains(query) || s.key.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        let groups = Dictionary(grouping: filtered, by: \.group)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summary
                groupChips
                Label("这个页面打开时会读取全部 \(model.catalog.sensors.count) 个传感器；离开后只读取控制风扇所需的几个。最低/最高为页面打开期间的记录。",
                      systemImage: "leaf")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                    ForEach(SensorGroup.allCases, id: \.self) { group in
                        if let sensors = groups[group], !sensors.isEmpty {
                            Section {
                                VStack(spacing: 0) {
                                    ForEach(sensors) { s in
                                        SensorRow(sensor: s)
                                        if s.id != sensors.last?.id { Divider().padding(.leading, 40) }
                                    }
                                }
                                .card(padding: 4)
                            } header: {
                                groupHeader(group, sensors: sensors)
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
        .searchable(text: $query, placement: .toolbar, prompt: "搜索传感器名称或 SMC 键")
        .navigationTitle("传感器")
    }

    private var summary: some View {
        HStack(spacing: 12) {
            ForEach([SensorSource.cpuMax, .gpuMax, .storage, .battery]) { s in
                TemperatureTile(source: s)
            }
        }
    }

    private var groupChips: some View {
        let counts = Dictionary(grouping: model.catalog.sensors, by: \.group).mapValues(\.count)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(title: "全部 \(model.catalog.sensors.count)", symbol: "square.grid.2x2", selected: groupFilter == nil) {
                    groupFilter = nil
                }
                ForEach(SensorGroup.allCases, id: \.self) { g in
                    if let count = counts[g] {
                        chip(title: "\(g.rawValue) \(count)", symbol: g.symbol, selected: groupFilter == g) {
                            groupFilter = groupFilter == g ? nil : g
                        }
                    }
                }
            }
        }
    }

    private func chip(title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.callout)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.06)))
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func groupHeader(_ group: SensorGroup, sensors: [SensorDescriptor]) -> some View {
        let values = sensors.compactMap { model.readings[$0.key] }
        return HStack {
            Label(group.rawValue, systemImage: group.symbol).font(.headline)
            Text("\(sensors.count)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let mx = values.max() {
                Text("最高 \(formatTemp(mx, decimals: 1))").foregroundStyle(Theme.temperature(mx))
                Text("平均 \(formatTemp(values.reduce(0, +) / Double(values.count), decimals: 1))").foregroundStyle(.secondary)
            }
        }
        .font(.callout.monospacedDigit())
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(.bar)
    }
}

struct SensorRow: View {
    @Environment(AppModel.self) private var model
    let sensor: SensorDescriptor

    var body: some View {
        let value = model.readings[sensor.key]
        let stats = model.stats[sensor.key]
        let favorite = model.config.favorites.contains(sensor.key)
        let color = value.map(Theme.temperature) ?? .secondary
        HStack(spacing: 12) {
            Button {
                model.toggleFavorite(sensor.key)
            } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .foregroundStyle(favorite ? Color.yellow : Color.secondary.opacity(0.5))
            }
            .buttonStyle(.plain)
            .help(favorite ? "从概览移除" : "固定到概览")
            .frame(width: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(sensor.name).lineLimit(1)
                Text(sensor.key).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            .frame(minWidth: 160, alignment: .leading)

            Spacer(minLength: 8)

            Sparkline(values: stats?.recent ?? [], color: color)
                .frame(width: 120, height: 22)

            VStack(alignment: .trailing, spacing: 1) {
                Text("最低 \(formatTemp(stats?.minValue, decimals: 1))")
                Text("最高 \(formatTemp(stats?.maxValue, decimals: 1))")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 80, alignment: .trailing)

            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.07))
                Capsule().fill(color)
                    .frame(width: 70 * CGFloat(min(max(((value ?? 20) - 20) / 85, 0.03), 1)))
            }
            .frame(width: 70, height: 5)

            Text(formatTemp(value, decimals: 1))
                .font(.body.monospacedDigit().weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 60, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}
