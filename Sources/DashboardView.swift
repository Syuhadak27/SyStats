import SwiftUI

/// Dashboard dipecah menjadi kartu-kartu yang masing-masing HANYA mengamati
/// objek yang dipakainya. Sebelumnya satu `DashboardView` besar mengamati
/// telemetry + thresholds + appState, sehingga setiap poll (tiap 1–2 detik) dan
/// setiap geseran slider membangun ulang SELURUH halaman (semua kartu, grid,
/// diagnostik). Sekarang poll telemetri hanya menyentuh kartu yang menampilkan
/// telemetri, dan slider threshold hanya menyentuh kartu threshold.
struct DashboardView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DashboardHeader()
                TelemetryGridCard()
                HStack(alignment: .top, spacing: 16) {
                    BatteryCard()
                    ThresholdCard()
                }
                DiagnosticsCard()
            }
            .padding(20)
        }
    }
}

// MARK: - Header

private struct DashboardHeader: View {
    @EnvironmentObject private var telemetry: TelemetryStore
    @EnvironmentObject private var preferences: PreferencesStore

    var body: some View {
        let snapshot = telemetry.snapshot
        Card {
            HStack(spacing: 16) {
                if let icon = AppBranding.icon(preferences: preferences) {
                    icon
                        .resizable()
                        .frame(width: 58, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("SyStats")
                        .font(.title2.weight(.bold))
                    Text("Read-only EFI/ACPI audit · live power telemetry · modular threshold adapters")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 8) {
                    StatusBadge(
                        title: snapshot.powerSource.label,
                        color: snapshot.powerSource == .ac ? .green : (snapshot.powerSource == .battery ? .orange : .gray),
                        symbol: snapshot.powerSource == .ac ? "bolt.fill" : "battery.75"
                    )
                    // String biasa, bukan `Text(date, style: .time)` — gaya itu
                    // memasang timer render sendiri yang terus menginvalidasi view.
                    Text("Updated \(snapshot.timestamp.formatted(date: .omitted, time: .standard))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - Live telemetry

private struct TelemetryGridCard: View {
    @EnvironmentObject private var telemetry: TelemetryStore
    @EnvironmentObject private var preferences: PreferencesStore

    private static let columns = [GridItem(.adaptive(minimum: 150), spacing: 12)]

    var body: some View {
        let snapshot = telemetry.snapshot
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(
                    title: "Live telemetry", systemImage: "waveform.path.ecg",
                    subtitle: String(format: "Polling every %.1f s", preferences.pollInterval)
                )
                LazyVGrid(columns: Self.columns, spacing: 12) {
                    StatTile(label: "Voltage", value: snapshot.voltageText, detail: snapshot.electrical.voltageSource, accent: .cyan)
                    StatTile(label: "Current", value: snapshot.currentText, detail: snapshot.electrical.currentSource, accent: .blue)
                    StatTile(label: "Power", value: snapshot.powerText, detail: snapshot.electrical.powerSourceName, accent: .mint)
                    StatTile(label: "CPU", value: snapshot.cpuText, detail: "Mach host statistics", accent: .purple)
                    StatTile(label: "RAM", value: snapshot.ramText, detail: "App + wired + compressed", accent: .indigo)
                    StatTile(label: "Fan", value: snapshot.fanText, detail: snapshot.fan.source, accent: .orange)
                    StatTile(label: "Temperature", value: snapshot.temperatureText, detail: snapshot.thermal.source, accent: .red)
                }
            }
        }
    }
}

// MARK: - Battery

private struct BatteryCard: View {
    @EnvironmentObject private var telemetry: TelemetryStore

    var body: some View {
        let snapshot = telemetry.snapshot
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "Battery", systemImage: "battery.100.bolt")
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(snapshot.batteryText)
                        .font(.system(size: 42, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    if let charging = snapshot.battery.isCharging {
                        StatusBadge(title: charging ? "Charging" : "Discharging", color: charging ? .green : .orange, symbol: charging ? "bolt.fill" : "bolt.slash")
                    }
                }
                Divider()
                detailRow("Cycle count", value: snapshot.battery.cycleCount.map(String.init) ?? "—")
                detailRow("Health", value: snapshot.battery.health ?? "Not reported")
                detailRow("Time remaining", value: snapshot.battery.timeRemainingMinutes.map { "\($0) min" } ?? "—")
                detailRow("Data source", value: snapshot.battery.source)
                Text("Battery state is read from IOPowerSources; no writes here.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption.weight(.medium)).lineLimit(1)
        }
    }
}

// MARK: - Threshold

private struct ThresholdCard: View {
    @EnvironmentObject private var thresholds: ThresholdController
    @EnvironmentObject private var preferences: PreferencesStore

    private var startBinding: Binding<Int> {
        Binding(get: { thresholds.startPercent },
                set: { thresholds.startPercent = $0 })
    }
    private var stopBinding: Binding<Int> {
        Binding(get: { thresholds.stopPercent },
                set: { thresholds.stopPercent = $0 })
    }
    private var adapterBinding: Binding<String> {
        Binding(get: { thresholds.selectedAdapterID },
                set: { thresholds.selectedAdapterID = $0 })
    }
    private var enabledBinding: Binding<Bool> {
        Binding(get: { preferences.thresholdEnabled },
                set: {
                    preferences.thresholdEnabled = $0
                    Task { await thresholds.apply() }
                })
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Charge threshold", systemImage: "slider.horizontal.3", subtitle: "Desired values vs. adapter-confirmed state")
                Toggle("Enable charge threshold", isOn: enabledBinding)
                    .toggleStyle(.switch)
                thresholdSlider(title: "Start charging at", value: startBinding, color: .orange)
                thresholdSlider(title: "Stop charging at", value: stopBinding, color: .green)

                if let validation = thresholds.validationMessage {
                    Label(validation, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Picker("Runtime adapter", selection: adapterBinding) {
                    ForEach(Array(thresholds.adapters.indices), id: \.self) { index in
                        Text(thresholds.adapters[index].displayName)
                            .tag(thresholds.adapters[index].id)
                    }
                }
                .pickerStyle(.segmented)
                .font(.caption)

                CapabilityBanner()

                HStack {
                    Button {
                        Task { await thresholds.apply() }
                    } label: {
                        Label(thresholds.isApplying ? "Applying…" : "Apply threshold", systemImage: "bolt.badge.clock")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(thresholds.validationMessage != nil || thresholds.isApplying)

                    Button {
                        Task { await thresholds.readFromAdapter() }
                    } label: {
                        Label("Read back", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }

                if let result = thresholds.lastResult {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(result.success ? .green : .red)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(result.message)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(result.success ? .green : .red)
                            Text(result.statusLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    ForEach(Array(result.details.enumerated()), id: \.offset) { _, detail in
                        Text("• \(detail)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if let confirmed = thresholds.confirmedConfiguration {
                    Text("Confirmed by adapter: start \(confirmed.startPercent)% / stop \(confirmed.stopPercent)%")
                        .font(.caption2)
                        .foregroundStyle(.green)
                } else {
                    Text("Not confirmed by hardware. Sliders show desired values only.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func thresholdSlider(title: String, value: Binding<Int>, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(value.wrappedValue)%")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(color)
            }
            Slider(value: Binding(
                get: { Double(value.wrappedValue) },
                set: { value.wrappedValue = Int($0.rounded()) }
            ), in: 0...100, step: 5)
            .tint(color)
        }
    }
}

/// Mengamati `AppState` di view sendiri supaya kartu threshold tidak ikut
/// render ulang saat scan EFI selesai, dan sebaliknya.
private struct CapabilityBanner: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        let capability = appState.runtimeCapability
        let inspection = appState.inspection
        let ok = capability.status == .available
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: ok ? "checkmark.circle.fill" : "info.circle.fill")
                    .foregroundStyle(ok ? .green : .orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(capability.humanTitle)
                        .font(.caption.weight(.semibold))
                    Text(capability.humanDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            DisclosureGroup("Detail teknis") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Probe runtime (IORegistry) berjalan otomatis; EFI hanya untuk audit tambahan dan tidak wajib di-mount.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text("Adapter runtime: \(capability.adapterID) · \(capability.displayName)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(Array(capability.reasons.enumerated()), id: \.offset) { _, reason in
                        Text("• \(reason)").font(.caption2).foregroundStyle(.secondary)
                    }
                    ForEach(Array(capability.evidence.enumerated()), id: \.offset) { _, item in
                        Text("• \(item)").font(.caption2).foregroundStyle(.tertiary)
                    }
                    if inspection.efiRoot != nil {
                        Divider().padding(.vertical, 2)
                        Text("Audit EFI: \(inspection.capability.humanTitle)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if !inspection.files.isEmpty {
                            Text("File ACPI: \(inspection.files.map(\.name).joined(separator: ", "))")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    } else {
                        Text("Audit EFI opsional: pilih atau mount EFI di Preferences.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.top, 4)
            }
            .font(.caption2)
        }
        .padding(10)
        // Solid, bukan `.ultraThinMaterial` (blur) — jauh lebih ringan.
        .background(Color(nsColor: .windowBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Diagnostics

private struct DiagnosticsCard: View {
    @EnvironmentObject private var telemetry: TelemetryStore

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Sensor & interface diagnostics", systemImage: "stethoscope")
                DiagnosticsList(messages: telemetry.snapshot.diagnostics)
                DisclosureGroup("Why some values may be unavailable") {
                    Text("macOS does not expose a public API for charger voltage/current or direct ACPI EC method calls. Missing sensor keys are shown as “—” and explained rather than replaced with mock data. Prefix-only previews in the app are never presented as live readings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                }
                .font(.caption)
            }
        }
    }
}
