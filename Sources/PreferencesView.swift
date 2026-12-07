import SwiftUI

struct PreferencesView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                MenuBarEditorCard()
                BehaviorCard()
                AssetsCard()
                AdvancedCard()
            }
            .padding(20)
        }
    }
}

// MARK: - Shared text fields

/// TextField dengan draft lokal.
///
/// Setiap ketikan TIDAK langsung menulis ke `PreferencesStore`. Nilai baru
/// dipublikasikan saat Enter, saat fokus hilang, atau (opsional) setelah user
/// berhenti mengetik. Dulu satu karakter memicu publish seluruh array menu bar
/// + encode JSON + update status item, yang membuat halaman Preferences
/// dirender ulang penuh per ketikan.
private struct CommittedTextField: View {
    private let placeholder: String
    @Binding private var text: String
    private let idleCommitDelay: Double?

    @State private var draft = ""
    @FocusState private var isFocused: Bool

    init(_ placeholder: String, text: Binding<String>, idleCommitDelay: Double? = nil) {
        self.placeholder = placeholder
        self._text = text
        self.idleCommitDelay = idleCommitDelay
    }

    var body: some View {
        TextField(placeholder, text: $draft)
            .textFieldStyle(.roundedBorder)
            .focused($isFocused)
            .onAppear { draft = text }
            .onSubmit { commit() }
            .onChange(of: isFocused) { focused in
                if focused {
                    draft = text
                } else {
                    commit()
                }
            }
            .onChange(of: text) { newValue in
                // Perubahan eksternal (preset/reset) hanya dicerminkan saat
                // field tidak sedang diedit, supaya draft user tidak tertimpa.
                if !isFocused { draft = newValue }
            }
            .task(id: draft) {
                guard isFocused, let delay = idleCommitDelay else { return }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                commit()
            }
    }

    private func commit() {
        guard draft != text else { return }
        text = draft
    }
}

/// TextField khusus offset EC (hex).
///
/// Draft disimpan lokal dan hanya di-commit bila hasil parse valid (1...0x99).
/// Versi lama menulis 0 untuk setiap input yang belum valid, lalu getter
/// mengembalikan "" untuk 0 — sehingga field menghapus ketikan user sendiri
/// di tengah jalan ("0", "0x", ...).
private struct HexOffsetField: View {
    @Binding var value: Int
    var placeholder = "0x00"

    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(placeholder, text: $draft)
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 90)
            .focused($isFocused)
            .onAppear { draft = Self.format(value) }
            .onChange(of: draft) { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    value = 0
                    return
                }
                let hex = (trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X"))
                    ? String(trimmed.dropFirst(2)) : trimmed
                guard !hex.isEmpty, let parsed = Int(hex, radix: 16) else { return }
                if (1...0x99).contains(parsed) {
                    value = parsed
                }
            }
            .onChange(of: isFocused) { focused in
                if !focused { draft = Self.format(value) }
            }
            .onChange(of: value) { newValue in
                if !isFocused { draft = Self.format(newValue) }
            }
    }

    private static func format(_ value: Int) -> String {
        value == 0 ? "" : String(format: "0x%02X", value)
    }
}

// MARK: - Menu bar editor

private struct MenuBarEditorCard: View {
    @EnvironmentObject private var preferences: PreferencesStore

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "Menu bar items",
                    systemImage: "menubar.rectangle",
                    subtitle: "Pilih, ubah label bebas, dan atur urutan item menu bar atas"
                )

                // Preset cepat. Mengubah preset menimpa daftar item saat ini.
                Picker("Preset", selection: Binding(
                    get: { preferences.menuBarModeRaw },
                    set: { raw in
                        preferences.applyMenuBarPreset(MenuBarMode(rawValue: raw) ?? .automatic)
                    }
                )) {
                    ForEach(MenuBarMode.allCases) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)

                if preferences.menuBarItemsAreCustom {
                    Label("Custom items aktif — memilih preset akan menimpanya.", systemImage: "hand.draw")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                // Live preview diisolasi di subview agar update 2 detik tidak
                // merender ulang TextField/List di halaman ini.
                MenuBarPreviewView()

                HStack {
                    Text("Separator").font(.caption)
                    CommittedTextField("(spasi)", text: separatorBinding, idleCommitDelay: 0.3)
                        .frame(maxWidth: 120)
                    Text("Label kosong = nilai saja (item tetap aktif).")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                // Daftar item: checkbox aktif, label bebas, drag untuk urutan.
                List {
                    // Berbasis ID item, BUKAN indeks. Dengan indeks, setelah item
                    // dihapus SwiftUI sempat memanggil binding lama dengan indeks
                    // yang sudah di luar array → crash "Index out of range", dan
                    // urutan drag-reorder ikut kacau.
                    ForEach(preferences.menuBarItems) { item in
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.up.arrow.down.circle")
                                .foregroundStyle(.tertiary)
                                .help("Tarik baris untuk mengubah urutan")
                            Toggle("", isOn: enabledBinding(for: item.id))
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                            Image(systemName: item.kind.symbol)
                                .foregroundStyle(.secondary)
                                .frame(width: 18)
                            CommittedTextField(
                                "Label (kosong = sembunyikan)",
                                text: labelBinding(for: item.id),
                                idleCommitDelay: 0.35
                            )
                            Spacer(minLength: 4)
                            LiveItemValue(kind: item.kind, enabled: item.enabled)
                            Button {
                                removeItem(item.id)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.borderless)
                            .help("Hapus item")
                        }
                        .opacity(item.enabled ? 1 : 0.55)
                    }
                    .onMove { indices, newOffset in
                        var items = preferences.menuBarItems
                        items.move(fromOffsets: indices, toOffset: newOffset)
                        preferences.menuBarItems = items
                        preferences.markMenuBarItemsCustom()
                    }
                    .onDelete { indices in
                        var items = preferences.menuBarItems
                        items.remove(atOffsets: indices)
                        preferences.menuBarItems = items
                        preferences.markMenuBarItemsCustom()
                    }
                }
                .listStyle(.plain)
                .frame(height: 210)
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(.quaternary, lineWidth: 1)
                }

                HStack {
                    Text("Tarik baris untuk mengubah urutan.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Menu {
                        ForEach(MenuBarItem.Kind.allCases) { kind in
                            Button {
                                addItem(kind)
                            } label: {
                                Label(kind.displayName, systemImage: kind.symbol)
                            }
                        }
                    } label: {
                        Label("Tambah item", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    Button("Reset ke preset") {
                        preferences.applyMenuBarPreset(preferences.menuBarMode)
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                }

                Toggle("Compact text (sembunyikan semua label)", isOn: compactBinding)
                    .toggleStyle(.switch)
                Toggle("Show menu bar icon", isOn: iconBinding)
                    .toggleStyle(.switch)
                Text("Unavailable sensors render as “—”. The status item updates on the selected polling interval without blocking the main thread.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func addItem(_ kind: MenuBarItem.Kind) {
        var items = preferences.menuBarItems
        items.append(MenuBarItem(kind: kind))
        preferences.menuBarItems = items
        preferences.markMenuBarItemsCustom()
    }

    private func removeItem(_ id: UUID) {
        var items = preferences.menuBarItems
        items.removeAll { $0.id == id }
        preferences.menuBarItems = items
        preferences.markMenuBarItemsCustom()
    }

    // MARK: Bindings

    private var separatorBinding: Binding<String> {
        Binding(
            get: { preferences.menuBarSeparator },
            set: {
                guard preferences.menuBarSeparator != $0 else { return }
                preferences.menuBarSeparator = $0
                preferences.markMenuBarItemsCustom()
            }
        )
    }

    /// Binding aman per item berdasarkan ID. Bila item sudah terhapus saat
    /// binding lama masih dievaluasi, getter memberi nilai netral & setter diabaikan.
    private func enabledBinding(for id: UUID) -> Binding<Bool> {
        Binding<Bool>(
            get: { preferences.menuBarItems.first { $0.id == id }?.enabled ?? false },
            set: { value in
                var items = preferences.menuBarItems
                guard let index = items.firstIndex(where: { $0.id == id }),
                      items[index].enabled != value else { return }
                items[index].enabled = value
                preferences.menuBarItems = items
                preferences.markMenuBarItemsCustom()
            }
        )
    }

    private func labelBinding(for id: UUID) -> Binding<String> {
        Binding<String>(
            get: { preferences.menuBarItems.first { $0.id == id }?.label ?? "" },
            set: { value in
                var items = preferences.menuBarItems
                guard let index = items.firstIndex(where: { $0.id == id }),
                      items[index].label != value else { return }
                items[index].label = value
                preferences.menuBarItems = items
                preferences.markMenuBarItemsCustom()
            }
        )
    }

    private var compactBinding: Binding<Bool> {
        Binding(get: { preferences.compactMenuBar }, set: { preferences.compactMenuBar = $0 })
    }

    private var iconBinding: Binding<Bool> {
        Binding(get: { preferences.showMenuBarIcon }, set: { preferences.showMenuBarIcon = $0 })
    }
}

// MARK: - Behavior

private struct BehaviorCard: View {
    @EnvironmentObject private var preferences: PreferencesStore

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Behavior", systemImage: "gearshape.2")
                HStack {
                    Text("Polling interval").font(.caption)
                    Spacer()
                    Text("\(preferences.pollInterval, specifier: "%.1f") s")
                        .font(.caption.weight(.bold).monospacedDigit())
                }
                Slider(value: intervalBinding, in: 1...10, step: 0.5)
                HStack {
                    Text("Threshold reapply").font(.caption)
                    Spacer()
                    Text("\(preferences.thresholdReapplyInterval, specifier: "%.1f") s")
                        .font(.caption.weight(.bold).monospacedDigit())
                }
                Slider(value: reapplyBinding, in: 1...30, step: 1)
                Toggle("Hide Dock icon (menu bar only)", isOn: dockBinding)
                    .toggleStyle(.switch)
                Toggle("Launch at login", isOn: loginBinding)
                    .toggleStyle(.switch)
            }
        }
    }

    private var intervalBinding: Binding<Double> {
        Binding(get: { preferences.pollInterval }, set: { preferences.pollInterval = $0 })
    }

    private var reapplyBinding: Binding<Double> {
        Binding(get: { preferences.thresholdReapplyInterval }, set: { preferences.thresholdReapplyInterval = $0 })
    }

    private var dockBinding: Binding<Bool> {
        Binding(get: { preferences.hideDockIcon }, set: { preferences.hideDockIcon = $0 })
    }

    private var loginBinding: Binding<Bool> {
        Binding(get: { preferences.launchAtLogin }, set: { preferences.launchAtLogin = $0 })
    }
}

// MARK: - Assets

private struct AssetsCard: View {
    @EnvironmentObject private var preferences: PreferencesStore

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Assets", systemImage: "photo", subtitle: "Bundled defaults come from icon.png and menu_bar.png at the project root")
                assetRow(
                    title: "Application icon (icon.png)",
                    path: pathBinding(\.appIconAssetPath),
                    placeholder: "Bundled AppIcon"
                ) { if let url = FilePickers.chooseFile(message: "Select a PNG image for the app icon") { preferences.appIconAssetPath = url.path } }
                assetRow(
                    title: "Menu bar icon (menu_bar.png)",
                    path: pathBinding(\.menuBarAssetPath),
                    placeholder: "Bundled MenuBarIcon (template)"
                ) { if let url = FilePickers.chooseFile(message: "Select a PNG image for the menu bar icon") { preferences.menuBarAssetPath = url.path } }
                Text("Menu bar images are forced to template rendering (monochrome) for sharp macOS rendering at any scale.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func assetRow(title: String, path: Binding<String>, placeholder: String, choose: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold))
            HStack {
                CommittedTextField(placeholder, text: path)
                Button("Choose…", action: choose)
                Button("Reset") { path.wrappedValue = "" }
                    .buttonStyle(.borderless)
            }
        }
    }

    private func pathBinding(_ keyPath: ReferenceWritableKeyPath<PreferencesStore, String>) -> Binding<String> {
        Binding(get: { preferences[keyPath: keyPath] }, set: { preferences[keyPath: keyPath] = $0 })
    }
}

// MARK: - Advanced adapters

private struct AdvancedCard: View {
    @EnvironmentObject private var preferences: PreferencesStore

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                // ViewBuilder di SDK macOS 13 maksimal 10 child langsung per
                // container. Group membungkus dua baris pertama agar total tetap 10.
                Group {
                    SectionHeader(title: "Advanced — YogaSMC / ThinkVPC", systemImage: "wrench.and.screwdriver", subtitle: "BCCS/BCSS via properti IOUserClient, bukan SMC key")
                    HStack {
                        Text("Battery index").font(.caption)
                        Picker("", selection: batteryIndexBinding) {
                            Text("ANY (0)").tag(0)
                            Text("PRIMARY (1)").tag(1)
                            Text("SECONDARY (2)").tag(2)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 280)
                    }
                }
                Toggle("Direct EC (ACPI WE1B + RE1B read-back)", isOn: ecDirectBinding)
                    .toggleStyle(.switch)
                HStack {
                    Text("Offset Start").font(.caption)
                    HexOffsetField(value: offsetBinding(\.ecStartOffset))
                    Text("Stop").font(.caption)
                    HexOffsetField(value: offsetBinding(\.ecStopOffset))
                    Text("Inhibit").font(.caption)
                    HexOffsetField(value: offsetBinding(\.ecInhibitOffset))
                }
                Text("Direct EC default MATI. Isi offset hex 0x01–0x99 HANYA yang sudah diverifikasi di mesin Anda; kosongkan untuk tidak menulis byte EC. Salah offset dapat mengubah fan/LED/sleep. Setiap penulisan diverifikasi dengan RE1B.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                Divider()
                HStack {
                    Text("Helper executable (opsional)").font(.caption)
                    CommittedTextField("/usr/local/bin/ectool", text: helperBinding)
                    Button("Choose…") {
                        if let url = FilePickers.chooseFile(message: "Select the helper executable") { preferences.helperCommandPath = url.path }
                    }
                }
                Text("Helper dipanggil: <path> <start%> <stop%>. Exit bukan 0 = gagal. Jalur ini tidak dipanggil berulang oleh timer reapply.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Divider()
                EFILocationSection()
                ResetPreferencesButton()
            }
        }
    }

    private var batteryIndexBinding: Binding<Int> {
        Binding(get: { preferences.batteryIndex },
                set: { preferences.batteryIndex = min(max($0, 0), 2) })
    }

    private var ecDirectBinding: Binding<Bool> {
        Binding(get: { preferences.ecDirectEnabled }, set: { preferences.ecDirectEnabled = $0 })
    }

    private var helperBinding: Binding<String> {
        Binding(get: { preferences.helperCommandPath }, set: { preferences.helperCommandPath = $0 })
    }

    private func offsetBinding(_ keyPath: ReferenceWritableKeyPath<PreferencesStore, Int>) -> Binding<Int> {
        Binding(get: { preferences[keyPath: keyPath] }, set: { preferences[keyPath: keyPath] = $0 })
    }
}

/// Bagian EFI dipisah supaya publish dari `AppState` (scan selesai / isScanning)
/// hanya merender ulang bagian ini, bukan seluruh halaman Preferences.
private struct EFILocationSection: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var preferences: PreferencesStore

    @State private var efiPartitions: [EFIMountService.Partition] = []
    @State private var efiMountMessage: String?
    @State private var efiMountMessageIsError = false
    @State private var isMountingEFI = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(
                title: "Lokasi EFI",
                systemImage: "folder.badge.gearshape",
                subtitle: "Audit ACPI opsional. ESP di-mount read-only; file tidak pernah diubah."
            )
            HStack {
                CommittedTextField("Otomatis (/Volumes/EFI/EFI)", text: efiPathBinding)
                Button("Choose…") {
                    if let url = FilePickers.chooseDirectory() {
                        preferences.efiFolderPath = url.path
                    }
                }
                Menu {
                    if efiPartitions.isEmpty {
                        Button("Scan partisi EFI") { loadEFIPartitions() }
                    } else {
                        ForEach(efiPartitions) { partition in
                            Button(partition.displayName) { mountEFI(partition) }
                        }
                        Divider()
                        Button("Scan ulang") { loadEFIPartitions() }
                    }
                } label: {
                    Label("Mount EFI", systemImage: "externaldrive.badge.checkmark")
                }
                .disabled(isMountingEFI)
                Button("Periksa") { appState.scanEFI() }
                    .buttonStyle(.borderless)
            }
            .onAppear { if efiPartitions.isEmpty { loadEFIPartitions() } }
            if let efiMountMessage {
                Text(efiMountMessage)
                    .font(.caption2)
                    .foregroundStyle(efiMountMessageIsError ? .red : .green)
            } else {
                Text("ESP tersembunyi dari Finder itu normal. “Mount EFI” memasangnya read-only lewat izin administrator.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if let root = appState.inspection.efiRoot {
                Text("Terdeteksi: \(root.path)")
                    .font(.caption2)
                    .foregroundStyle(.green)
            } else {
                Text("Belum terdeteksi otomatis. Pilih folder EFI bila perlu.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var efiPathBinding: Binding<String> {
        Binding(get: { preferences.efiFolderPath }, set: { preferences.efiFolderPath = $0 })
    }

    // MARK: EFI mount (read-only)

    private func loadEFIPartitions() {
        Task.detached(priority: .utility) {
            do {
                let partitions = try EFIMountService.listPartitions()
                await MainActor.run {
                    efiPartitions = partitions
                    if partitions.isEmpty {
                        efiMountMessage = "Tidak ada partisi EFI ditemukan."
                        efiMountMessageIsError = true
                    }
                }
            } catch {
                await MainActor.run {
                    efiMountMessage = error.localizedDescription
                    efiMountMessageIsError = true
                }
            }
        }
    }

    private func mountEFI(_ partition: EFIMountService.Partition) {
        guard !isMountingEFI else { return }
        isMountingEFI = true
        efiMountMessage = "Meminta izin administrator untuk mount read-only \(partition.deviceIdentifier)…"
        efiMountMessageIsError = false
        Task.detached(priority: .utility) {
            do {
                let mountPoint = try EFIMountService.mountReadOnly(partition)
                await MainActor.run {
                    isMountingEFI = false
                    efiMountMessage = "EFI \(partition.deviceIdentifier) ter-mount read-only di \(mountPoint)."
                    efiMountMessageIsError = false
                    let efiRoot = (mountPoint as NSString).appendingPathComponent("EFI")
                    preferences.efiFolderPath = FileManager.default.fileExists(atPath: efiRoot)
                        ? efiRoot : mountPoint
                    appState.scanEFI()
                    loadEFIPartitions()
                }
            } catch {
                await MainActor.run {
                    isMountingEFI = false
                    efiMountMessage = error.localizedDescription
                    efiMountMessageIsError = true
                }
            }
        }
    }
}

private struct ResetPreferencesButton: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var preferences: PreferencesStore
    @EnvironmentObject private var thresholds: ThresholdController

    var body: some View {
        Button("Reset all preferences") {
            let domain = Bundle.main.bundleIdentifier ?? "com.systats.app"
            UserDefaults.standard.removePersistentDomain(forName: domain)
            preferences.efiFolderPath = ""
            preferences.pollInterval = 2.0
            preferences.menuBarMode = .automatic
            preferences.menuBarItems = MenuBarItem.preset(for: .automatic)
            preferences.menuBarSeparator = " "
            preferences.menuBarItemsAreCustom = false
            preferences.compactMenuBar = false
            preferences.showMenuBarIcon = true
            preferences.thresholdEnabled = true
            preferences.batteryIndex = 1
            preferences.ecDirectEnabled = false
            preferences.ecStartOffset = 0
            preferences.ecStopOffset = 0
            preferences.ecInhibitOffset = 0
            preferences.thresholdReapplyInterval = 3.0
            preferences.thresholdAutoReapply = false
            preferences.helperCommandPath = ""
            // Sebelumnya TIDAK ikut di-reset: path aset kustom, adapter,
            // nilai threshold, ikon Dock, dan launch-at-login.
            preferences.menuBarAssetPath = ""
            preferences.appIconAssetPath = ""
            preferences.hideDockIcon = false
            preferences.launchAtLogin = false
            thresholds.selectedAdapterID = "thinkVPC"
            thresholds.startPercent = 75
            thresholds.stopPercent = 85
            appState.scanEFI()
        }
        .buttonStyle(.bordered)
    }
}

// MARK: - Live preview

/// Live preview diisolasi supaya hanya tile ini yang render ulang tiap poll
/// 2 detik — bukan seluruh halaman Preferences yang sedang diedit user.
private struct MenuBarPreviewView: View {
    @EnvironmentObject private var telemetry: TelemetryStore
    @EnvironmentObject private var preferences: PreferencesStore

    var body: some View {
        let text = telemetry.snapshot.menuBarText(
            items: preferences.menuBarItems,
            separator: preferences.menuBarSeparator,
            compact: preferences.compactMenuBar
        )
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "waveform.path.ecg").foregroundStyle(Color.accentColor)
                Text("Live preview").font(.caption.weight(.semibold))
                Spacer()
            }
            Text(text.isEmpty ? "—" : text)
                .font(.system(.body, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                // Solid fill, bukan material: jauh lebih murah saat dirender
                // ulang tiap 2 detik.
                .background(Color(nsColor: .windowBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Nilai live per kind. Dipisah supaya perubahan telemetri tidak merender
/// ulang baris TextField/checkbox di PreferencesView.
private struct LiveItemValue: View {
    @EnvironmentObject private var telemetry: TelemetryStore
    let kind: MenuBarItem.Kind
    let enabled: Bool

    var body: some View {
        Text(telemetry.snapshot.valueText(for: kind))
            .font(.caption.monospacedDigit())
            .foregroundStyle(enabled ? .primary : .secondary)
    }
}
