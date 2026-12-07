import Foundation

/// Snapshot `Sendable` dari preferensi yang dibutuhkan adapter. Dibuat di main
/// actor lalu dioper ke pekerjaan background, supaya `PreferencesStore`
/// (ObservableObject) tidak pernah dibaca dari thread lain saat menulis
/// hardware.
struct ThresholdWriteContext: Sendable {
    var thresholdEnabled: Bool
    var batteryIndex: Int
    var ecDirectEnabled: Bool
    var ecStartOffset: Int
    var ecStopOffset: Int
    var ecInhibitOffset: Int
    var helperCommandPath: String

    @MainActor
    init(preferences: PreferencesStore) {
        thresholdEnabled = preferences.thresholdEnabled
        batteryIndex = preferences.batteryIndex
        ecDirectEnabled = preferences.ecDirectEnabled
        ecStartOffset = preferences.ecStartOffset
        ecStopOffset = preferences.ecStopOffset
        ecInhibitOffset = preferences.ecInhibitOffset
        helperCommandPath = preferences.helperCommandPath
    }
}

/// Modular write adapters. Setiap adapter jujur tentang apa yang benar-benar
/// bisa dilakukan; kegagalan tidak pernah dilaporkan sebagai sukses.
protocol ThresholdAdapting {
    var id: String { get }
    var displayName: String { get }
    var detail: String { get }
    func read() async -> ThresholdConfiguration?
    func write(start: Int, stop: Int, context: ThresholdWriteContext) async -> ThresholdOperationResult
    func statusDescription() async -> String?
}

extension ThresholdAdapting {
    func statusDescription() async -> String? { nil }
}

// MARK: - YogaSMC / ThinkVPC (jalur utama, sesuai repo referensi)

/// Threshold YogaSMC 1.5.3 memakai properti IOUserClient ThinkVPC:
/// `setCMstart` → ACPI `BCCS`, `setCMstop` → `BCSS`. BUKAN SMC key.
/// Opsi lanjutan menulis byte EC langsung lewat `WE1B` lalu verifikasi `RE1B`.
struct ThinkVPCAdapter: ThresholdAdapting {
    let id = "thinkVPC"
    let displayName = "YogaSMC / ThinkVPC"
    let detail = "ACPI BCCS/BCSS via ThinkVPC · opsional EC langsung (WE1B + RE1B read-back)"

    func read() async -> ThresholdConfiguration? {
        // BCTG/BCSG dipakai untuk verifikasi read-back setelah menulis
        // (lihat write). Belum dipakai sebagai sumber nilai UI karena adapter
        // tidak tahu indeks baterai yang sedang dipilih tanpa konteks.
        nil
    }

    func statusDescription() async -> String? {
        guard let raw = YogaSMCBridge.shared.rawBatteryStatus() else {
            return "BAT_PRIMARY belum bisa dibaca dari ThinkVPC."
        }
        let text = raw.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        return "BAT_PRIMARY (diagnostik): \(text). Byte rendah = persentase, byte tinggi = flag; BCTG/BCSG dipakai untuk verifikasi read-back setelah menulis, bukan sebagai sumber nilai UI."
    }

    func write(start: Int, stop: Int, context: ThresholdWriteContext) async -> ThresholdOperationResult {
        if let validation = ThresholdValidation.message(start: start, stop: stop) {
            return ThresholdOperationResult(success: false, message: validation)
        }
        let enabled = context.thresholdEnabled
        let battery = min(max(context.batteryIndex, 0), 2)
        // YogaSMCPane mengirim 0 untuk stop 100%.
        let ysmcStop = stop >= 100 ? 0 : stop
        var props: [String: Any] = [
            "Battery": battery,
            "setCMstart": enabled ? start : 0,
            "setCMstop": enabled ? ysmcStop : 0,
        ]
        if !enabled { props["setCMInhibitCharge"] = 0 }

        var details: [String] = [
            "Battery=\(battery) dikirim lebih dulu (0=ANY, 1=PRIMARY, 2=SECONDARY).",
            enabled
                ? "ACPI BCCS(start=\(start)%) / BCSS(stop=\(stop)% → dikirim \(ysmcStop)) via ThinkVPC."
                : "Threshold dimatikan: start=0, stop=0, inhibit=0 (pengisian penuh normal).",
        ]

        do {
            try YogaSMCBridge.shared.setProperties([
                ["Battery": battery],
                props,
            ])
        } catch {
            return ThresholdOperationResult(
                success: false,
                message: "Gagal menulis ke ThinkVPC.",
                details: details + [(error as? LocalizedError)?.errorDescription ?? error.localizedDescription]
            )
        }

        var directVerified = false
        if context.ecDirectEnabled {
            let direct = applyDirectEC(
                start: start, stop: stop, enabled: enabled, context: context,
                details: &details
            )
            directVerified = direct.verified
            if !direct.attempted {
                details.append("Direct EC aktif tetapi offset Start/Stop belum diisi — tidak ada byte EC yang ditulis.")
            }
        } else {
            details.append("Direct EC (WE1B) nonaktif. Verifikasi memakai read-back BCTG/BCSG dari ThinkVPC.")
        }

        // Verifikasi read-back seperti REFRENSI/batterythreshold.cpp: baca
        // BCTG/BCSG, ambil byte rendah, lalu bandingkan dengan nilai yang
        // dikirim. 0 pada stop berarti 100% (tidak dibatasi).
        let expectedStart = enabled ? start : 0
        let expectedStop = enabled ? ysmcStop : 0
        func normalisedStop(_ value: Int) -> Int { value == 0 ? 100 : value }

        let verifyTargets: [(label: String, property: String)]
        switch battery {
        case 2: verifyTargets = [("Battery 2", "BAT_SECONDARY")]
        case 0: verifyTargets = [("Battery 1", "BAT_PRIMARY"), ("Battery 2", "BAT_SECONDARY")]
        default: verifyTargets = [("Battery 1", "BAT_PRIMARY")]
        }

        var readbackChecked = false
        var readbackMatched = true
        for target in verifyTargets {
            guard let read = YogaSMCBridge.shared.batteryThresholds(property: target.property) else {
                if battery == 0 && target.property == "BAT_SECONDARY" {
                    details.append("\(target.property): tidak tersedia (baterai kedua tidak terpasang) — dilewati.")
                } else {
                    details.append("\(target.property): BCTG/BCSG tidak bisa dibaca; hasil tulis belum terverifikasi.")
                }
                continue
            }
            readbackChecked = true
            let readStop = normalisedStop(read.stop)
            let wantStop = normalisedStop(expectedStop)
            let matches = read.start == expectedStart && readStop == wantStop
            details.append(String(
                format: "Read-back %@ %@: BCTG=%d%% BCSG=%d%% (harapan %d%%/%d%%)%@",
                target.label, target.property, read.start, readStop,
                expectedStart, wantStop, matches ? "" : " [MISMATCH]"
            ))
            if !matches { readbackMatched = false }
        }
        let readbackVerified = readbackChecked && readbackMatched

        if let raw = YogaSMCBridge.shared.rawBatteryStatus() {
            details.append("BAT_PRIMARY: \(raw.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) (diagnostik).")
        }

        // Tidak cocok = gagal, sama seperti CLI referensi. Tidak terbaca =
        // tulis tetap dianggap berhasil tetapi jujur dilaporkan belum terverifikasi.
        if readbackChecked && !readbackMatched {
            return ThresholdOperationResult(
                success: false,
                verified: false,
                message: "Threshold dikirim, tetapi verifikasi BCTG/BCSG tidak cocok.",
                details: details
            )
        }

        let verified = readbackVerified || directVerified
        return ThresholdOperationResult(
            success: true,
            verified: verified,
            message: verified
                ? "Threshold diterapkan dan terverifikasi."
                : "Threshold diterapkan ke ThinkVPC (belum terverifikasi).",
            details: details
        )
    }

    private func applyDirectEC(
        start: Int, stop: Int, enabled: Bool,
        context: ThresholdWriteContext, details: inout [String]
    ) -> (attempted: Bool, verified: Bool) {
        func valid(_ value: Int) -> UInt8? {
            (1...0x99).contains(value) ? UInt8(value) : nil
        }
        guard let startOffset = valid(context.ecStartOffset),
              let stopOffset = valid(context.ecStopOffset) else {
            return (false, false)
        }

        let desiredStart = UInt8(enabled ? min(max(start, 0), 100) : 0)
        let desiredStop = UInt8(enabled ? (stop >= 100 ? 0 : min(max(stop, 0), 100)) : 0)
        let bridge = YogaSMCBridge.shared

        func writeIfNeeded(_ offset: UInt8, _ desired: UInt8, _ label: String) -> Bool {
            do {
                let before = try bridge.readECByte(offset)
                if before == desired {
                    details.append(String(format: "RE1B %@ 0x%02X sudah 0x%02X (tidak ditulis ulang).", label, offset, desired))
                    return true
                }
                try bridge.writeECByte(offset, desired)
                let after = try bridge.readECByte(offset)
                let ok = after == desired
                details.append(String(
                    format: "WE1B %@ 0x%02X ← 0x%02X (sebelum 0x%02X, read-back 0x%02X)%@",
                    label, offset, desired, before, after, ok ? "" : " [MISMATCH]"
                ))
                return ok
            } catch {
                details.append("[BatteryEC] \(label) gagal: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
                return false
            }
        }

        let startOK = writeIfNeeded(startOffset, desiredStart, "start")
        let stopOK = writeIfNeeded(stopOffset, desiredStop, "stop")
        var inhibitOK = true
        if let inhibit = valid(context.ecInhibitOffset) {
            inhibitOK = writeIfNeeded(inhibit, 0, "inhibit")
        }
        return (true, startOK && stopOK && inhibitOK)
    }
}

// MARK: - VirtualSMC (read-only, jujur)

/// VirtualSMC/SMCBatteryManager mengekspos status baterai, tetapi tidak ada
/// path write threshold yang terdokumentasi. Tidak pernah berpura-pura menulis.
struct VirtualSMCAdapter: ThresholdAdapting {
    let id = "virtualSMC"
    let displayName = "VirtualSMC (read-only)"
    let detail = "Hanya status baterai. Tidak ada jalur BCCS/BCSS tanpa YogaSMC."

    func read() async -> ThresholdConfiguration? { nil }

    func write(start: Int, stop: Int, context: ThresholdWriteContext) async -> ThresholdOperationResult {
        ThresholdOperationResult(
            success: false,
            message: "VirtualSMC tidak memiliki jalur tulis threshold.",
            details: [
                "Gunakan YogaSMC/ThinkVPC (ACPI BCCS/BCSS) atau helper eksternal.",
                "Tidak ada nilai yang diubah.",
            ]
        )
    }
}

// MARK: - External helper (user-supplied tool)

/// Menjalankan executable dengan argumen `<start%> <stop%>` tanpa shell.
/// Exit code bukan 0 selalu dilaporkan gagal beserta stdout/stderr.
struct ExternalHelperAdapter: ThresholdAdapting {
    let id = "externalHelper"
    let displayName = "External helper"
    let detail = "Menjalankan: <path> <start%> <stop%>"

    func read() async -> ThresholdConfiguration? { nil }

    func write(start: Int, stop: Int, context: ThresholdWriteContext) async -> ThresholdOperationResult {
        if let message = ThresholdValidation.message(start: start, stop: stop) {
            return ThresholdOperationResult(success: false, message: message)
        }
        let path = (context.helperCommandPath as NSString).expandingTildeInPath
        guard !path.isEmpty else {
            return ThresholdOperationResult(
                success: false,
                message: "Helper belum dikonfigurasi.",
                details: ["Isi path executable di Menu Bar & Preferences → Advanced."]
            )
        }
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return ThresholdOperationResult(
                success: false,
                message: "Helper tidak bisa dieksekusi.",
                details: [path, "Jalankan chmod +x pada helper tersebut."]
            )
        }
        return await Task.detached(priority: .utility) { () -> ThresholdOperationResult in
            do {
                let outcome = try HelperProcessRunner.run(
                    path: path,
                    arguments: [String(start), String(stop)],
                    timeout: 60
                )
                let out = String(data: outcome.stdout, encoding: .utf8) ?? ""
                let err = String(data: outcome.stderr, encoding: .utf8) ?? ""
                let succeeded = !outcome.timedOut && outcome.status == 0
                var details = ["Exit status: \(outcome.status)"]
                if outcome.timedOut {
                    details.append("Helper dihentikan setelah timeout \(Int(outcome.timeout)) detik.")
                }
                if !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    details.append("stdout: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
                }
                if !err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    details.append("stderr: \(err.trimmingCharacters(in: .whitespacesAndNewlines))")
                }
                return ThresholdOperationResult(
                    success: succeeded,
                    message: outcome.timedOut
                        ? "Helper timeout."
                        : (succeeded ? "Helper melaporkan sukses." : "Helper gagal — lihat detail."),
                    details: details
                )
            } catch {
                return ThresholdOperationResult(
                    success: false,
                    message: "Gagal menjalankan helper: \(error.localizedDescription)",
                    details: [path]
                )
            }
        }.value
    }
}

/// Menjalankan helper secara sinkron (dipanggil dari `Task.detached`) dengan
/// drain pipe dan timeout.
private enum HelperProcessRunner {
    struct Outcome {
        var status: Int32
        var stdout: Data
        var stderr: Data
        var timedOut: Bool
        var timeout: TimeInterval
    }

    static func run(path: String, arguments: [String], timeout: TimeInterval) throws -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()

        // Drain kedua pipe sambil proses berjalan. Membaca setelah
        // waitUntilExit() bisa deadlock bila output > buffer pipe.
        let outBox = HelperOutputBox()
        let errBox = HelperOutputBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.append(stdout.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.append(stderr.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        var timedOut = false
        if group.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
        }
        process.waitUntilExit()
        if timedOut {
            // Beri pembaca pipe kesempatan menyelesaikan sisa output.
            _ = group.wait(timeout: .now() + 5)
        }

        return Outcome(
            status: process.terminationStatus,
            stdout: outBox.value,
            stderr: errBox.value,
            timedOut: timedOut,
            timeout: timeout
        )
    }
}

/// Penampung data dari thread pembaca pipe.
private final class HelperOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(data)
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
