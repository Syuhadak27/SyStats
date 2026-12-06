import Foundation

/// Menemukan partisi EFI System Partition (ESP) dan memasangnya **read-only**.
///
/// ESP sengaja disembunyikan dari Finder, tetapi bukan berarti tidak bisa
/// dipakai: mount read-only sudah cukup untuk audit ACPI dan menjamin app tidak
/// pernah mengubah file OpenCore. Mount membutuhkan hak administrator, jadi
/// pengguna menerima prompt otorisasi standar macOS.
enum EFIMountService {
    struct Partition: Identifiable, Equatable {
        let deviceIdentifier: String
        let volumeName: String?
        let size: UInt64
        let mountPoint: String?

        var id: String { deviceIdentifier }
        var isMounted: Bool { !(mountPoint ?? "").isEmpty }

        var displayName: String {
            var parts = [deviceIdentifier]
            if let volumeName, !volumeName.isEmpty { parts.append(volumeName) }
            if size > 0 {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
            }
            if let mountPoint, !mountPoint.isEmpty { parts.append("→ \(mountPoint)") }
            return parts.joined(separator: " · ")
        }
    }

    enum MountError: LocalizedError {
        case noPartitions
        case invalidIdentifier(String)
        case diskutilFailed(String)
        case authorizationCancelled

        var errorDescription: String? {
            switch self {
            case .noPartitions:
                return "Tidak ada partisi EFI yang ditemukan."
            case .invalidIdentifier(let identifier):
                return "Identifier disk tidak valid: \(identifier)"
            case .diskutilFailed(let message):
                return message
            case .authorizationCancelled:
                return "Izin administrator dibatalkan."
            }
        }
    }

    private static let diskutil = "/usr/sbin/diskutil"
    private static let osascript = "/usr/bin/osascript"

    /// Membaca daftar ESP dari `diskutil list -plist` (read-only).
    static func listPartitions() throws -> [Partition] {
        let output = try run(diskutil, arguments: ["list", "-plist"])
        guard
            let plist = try PropertyListSerialization.propertyList(from: output, options: [], format: nil) as? [String: Any],
            let disks = plist["AllDisksAndPartitions"] as? [[String: Any]]
        else {
            throw MountError.diskutilFailed("Output diskutil tidak bisa dibaca.")
        }

        var partitions: [Partition] = []
        for disk in disks {
            guard let entries = disk["Partitions"] as? [[String: Any]] else { continue }
            for entry in entries {
                let content = entry["Content"] as? String ?? ""
                let isESP = content.caseInsensitiveCompare("EFI") == .orderedSame
                    || content.localizedCaseInsensitiveContains("EFI System Partition")
                guard isESP, let identifier = entry["DeviceIdentifier"] as? String else { continue }
                partitions.append(Partition(
                    deviceIdentifier: identifier,
                    volumeName: entry["VolumeName"] as? String,
                    size: (entry["Size"] as? NSNumber)?.uint64Value ?? 0,
                    mountPoint: entry["MountPoint"] as? String
                ))
            }
        }
        return partitions.sorted {
            $0.deviceIdentifier.localizedStandardCompare($1.deviceIdentifier) == .orderedAscending
        }
    }

    /// Mount read-only lewat prompt administrator macOS. Mengembalikan mount
    /// point sebenarnya (bisa `/Volumes/EFI`, `/Volumes/EFI 1`, dst.).
    static func mountReadOnly(_ partition: Partition) throws -> String {
        let identifier = partition.deviceIdentifier
        guard identifier.range(of: #"^disk[0-9]+s[0-9]+$"#, options: .regularExpression) != nil else {
            throw MountError.invalidIdentifier(identifier)
        }
        if let mountPoint = partition.mountPoint, !mountPoint.isEmpty {
            return mountPoint
        }

        // Identifier sudah divalidasi regex di atas, jadi tidak ada input bebas
        // yang masuk ke shell AppleScript.
        let script = "do shell script \"\(diskutil) mount readOnly \(identifier)\" with administrator privileges"
        do {
            _ = try run(osascript, arguments: ["-e", script])
        } catch let error as RunError {
            let message = error.stderr.isEmpty ? error.stdout : error.stderr
            if error.status == 1,
               message.localizedCaseInsensitiveContains("cancel") || message.contains("-128") {
                throw MountError.authorizationCancelled
            }
            throw MountError.diskutilFailed(message.isEmpty ? "Mount EFI gagal." : message)
        }

        let info = try run(diskutil, arguments: ["info", "-plist", identifier])
        guard
            let plist = try PropertyListSerialization.propertyList(from: info, options: [], format: nil) as? [String: Any],
            let mountPoint = plist["MountPoint"] as? String,
            !mountPoint.isEmpty
        else {
            throw MountError.diskutilFailed("EFI ter-mount tetapi mount point tidak terbaca.")
        }
        return mountPoint
    }

    private struct RunError: Error {
        let status: Int32
        let stderr: String
        let stdout: String
    }

    /// Menjalankan executable tanpa shell. Non-zero exit selalu dilempar
    /// beserta stderr supaya UI bisa menampilkan penyebab sebenarnya.
    @discardableResult
    private static func run(_ executable: String, arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()

        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errorOutput = stderr.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            throw RunError(
                status: process.terminationStatus,
                stderr: String(data: errorOutput, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                stdout: String(data: output, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            )
        }
        return output
    }
}
