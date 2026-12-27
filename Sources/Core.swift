// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CryptoKit
import IOKit
import Darwin

struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct CommandResult {
    let data: Data
    let error: String
    let status: Int32
}

enum Command {
    // Files avoid pipe-capacity deadlocks for large SMART JSON or stderr output.
    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval = 45) throws -> CommandResult {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let out = folder.appendingPathComponent("stdout")
        let err = folder.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: out.path, contents: nil, attributes: [.posixPermissions: 0o600])
        FileManager.default.createFile(atPath: err.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let outHandle = try FileHandle(forWritingTo: out)
        let errHandle = try FileHandle(forWritingTo: err)
        defer { try? outHandle.close(); try? errHandle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "HOME": "/var/empty"]
        process.standardOutput = outHandle; process.standardError = errHandle
        process.standardInput = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 3) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 3)
            }
            throw ToolError("The operation timed out. Its outcome is unknown. Refresh before retrying.")
        }
        return CommandResult(data: try Data(contentsOf: out),
                             error: String(decoding: try Data(contentsOf: err), as: UTF8.self),
                             status: process.terminationStatus)
    }
    static func plist(_ args: [String]) throws -> [String: Any] {
        let result = try run("/usr/sbin/diskutil", args)
        guard result.status == 0,
              let dict = try PropertyListSerialization.propertyList(from: result.data, format: nil) as? [String: Any]
        else { throw ToolError(result.error.isEmpty ? String(decoding: result.data, as: UTF8.self) : result.error) }
        return dict
    }
}

struct USBIdentity: Codable, Equatable {
    var location: UInt32
    var vendor: Int
    var product: Int
    var serial: String
    var entryID: UInt64
    var label: String { String(format: "%04x:%04x", vendor, product) }
}

struct Disk: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var size: UInt64
    var bus: String
    var isInternal: Bool
    var solidState: Bool
    var smartStatus: String
    var identity: String
    var usb: USBIdentity?
    var isBoot: Bool
    var capacity: String { ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .decimal) }
    var kind: String { bus == "USB" ? "USB storage" : bus.contains("NVMe") || bus == "Apple Fabric" ? "NVMe SSD" : solidState ? "SSD" : "Hard drive" }
}

enum Inventory {
    static func validDisk(_ text: String) -> Bool {
        text.hasPrefix("disk") && text.utf8.count > 4 && text.utf8.dropFirst(4).allSatisfy { $0 >= 48 && $0 <= 57 }
    }
    static func mediaEntryID(_ bsd: String) -> UInt64 {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
        guard entry != 0 else { return 0 }
        defer { IOObjectRelease(entry) }
        var value: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(entry, &value)
        return value
    }
    static func usb(_ bsd: String) -> USBIdentity? {
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
        func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        for _ in 0..<40 {
            if entry == 0 { break }
            if IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 || IOObjectConformsTo(entry, "IOUSBDevice") != 0 {
                var registryID: UInt64 = 0
                IORegistryEntryGetRegistryEntryID(entry, &registryID)
                let value = USBIdentity(location: (property(entry, "locationID") as? NSNumber)?.uint32Value ?? 0,
                                        vendor: (property(entry, "idVendor") as? NSNumber)?.intValue ?? 0,
                                        product: (property(entry, "idProduct") as? NSNumber)?.intValue ?? 0,
                                        serial: property(entry, "USB Serial Number") as? String ?? "",
                                        entryID: registryID)
                IOObjectRelease(entry)
                return value.location == 0 ? nil : value
            }
            var parent: io_registry_entry_t = 0
            IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry); entry = parent
        }
        if entry != 0 { IOObjectRelease(entry) }
        return nil
    }
    static func load() throws -> [Disk] {
        let root = try Command.plist(["info", "-plist", "/"])
        let bootStores = (root["APFSPhysicalStores"] as? [[String: Any]] ?? []).compactMap { $0["APFSPhysicalStore"] as? String }
        let rootWhole = root["ParentWholeDisk"] as? String ?? ""
        let list = try Command.plist(["list", "-plist", "physical"])
        guard let physical = list["AllDisksAndPartitions"] as? [[String: Any]] else { throw ToolError("macOS returned no physical disk inventory.") }
        return try physical.map { row in
            guard let bsd = row["DeviceIdentifier"] as? String, validDisk(bsd) else { throw ToolError("Invalid disk identifier from macOS.") }
            let info = try Command.plist(["info", "-plist", bsd])
            let size = (info["TotalSize"] as? NSNumber)?.uint64Value ?? 0
            let u = usb(bsd)
            let model = info["MediaName"] as? String ?? "Disk"
            let tree = info["DeviceTreePath"] as? String ?? ""
            let mediaID = mediaEntryID(bsd)
            guard mediaID != 0 else { throw ToolError("A drive disconnected during discovery. Refresh the list.") }
            let material = "\(bsd)|\(size)|\(model)|\(tree)|\(mediaID)|\(u?.entryID ?? 0)|\(u?.serial ?? "")"
            let token = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
            let boot = bsd == rootWhole || bootStores.contains { $0 == bsd || $0.hasPrefix(bsd + "s") }
            return Disk(id: bsd, name: model, size: size,
                        bus: info["BusProtocol"] as? String ?? "Unknown",
                        isInternal: info["Internal"] as? Bool ?? true,
                        solidState: info["SolidState"] as? Bool ?? false,
                        smartStatus: info["SMARTStatus"] as? String ?? "Unknown",
                        identity: token, usb: u, isBoot: boot)
        }
    }
}

struct Attribute: Identifiable {
    var id: String; var name: String; var value: String; var detail: String; var warning: Bool
}

struct MountedVolume {
    let uuid: String
    let mountPoint: String
}

enum VolumeInventory {
    static func mounted(on disk: Disk) throws -> [MountedVolume] {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { throw ToolError("Cannot inspect mounted filesystems; stopped before USB capture.") }
        var volumes: [MountedVolume] = []
        for index in 0..<Int(count) {
            var fs = mounts[index]
            let source = withUnsafePointer(to: &fs.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
            }
            guard source.hasPrefix("/dev/disk") else { continue }
            let info = try Command.plist(["info", "-plist", source])
            let parent = info["ParentWholeDisk"] as? String ?? ""
            let stores = (info["APFSPhysicalStores"] as? [[String: Any]] ?? []).compactMap { $0["APFSPhysicalStore"] as? String }
            guard parent == disk.id || stores.contains(where: { $0 == disk.id || $0.hasPrefix(disk.id + "s") }) else { continue }
            guard let uuid = info["VolumeUUID"] as? String ?? info["DiskUUID"] as? String,
                  let point = info["MountPoint"] as? String, !point.isEmpty else {
                throw ToolError("Cannot safely identify a mounted volume for restoration.")
            }
            guard point != "/", !point.hasPrefix("/System/") else { throw ToolError("The selected disk contains a system volume.") }
            volumes.append(MountedVolume(uuid: uuid, mountPoint: point))
        }
        return volumes
    }
    static func requestRemovableConsent(for disk: Disk) throws {
        guard disk.usb != nil, !disk.isBoot, !disk.isInternal else { throw ToolError("USB capture is refused for internal or startup disks.") }
        let mounted = try self.mounted(on: disk)
        guard !mounted.isEmpty else {
            throw ToolError("Mount a volume on this disk once to allow Removable Volumes access, then retry. USB capture has not started.")
        }
        for volume in mounted {
            do {
                _ = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: volume.mountPoint), includingPropertiesForKeys: [])
            } catch {
                throw ToolError("Allow SiliconSMART to access Removable Volumes in System Settings → Privacy & Security → Files & Folders, then retry. Full Disk Access is not requested.\n" + error.localizedDescription)
            }
        }
    }
}

struct HealthReport {
    let json: [String: Any]
    let raw: Data
    var smart: [String: Any] { json["smart_status"] as? [String: Any] ?? [:] }
    var nvme: [String: Any] { json["nvme_smart_health_information_log"] as? [String: Any] ?? [:] }
    var passed: Bool? { smart["passed"] as? Bool }
    var status: String {
        if passed == false { return "Action needed" }
        if hasWarning { return "Review warnings" }
        if passed == true { return "SMART passed" }
        return "SMART unavailable"
    }
    private var plextorThermalFlag: UInt32? {
        guard model == "PLEXTOR PX-256M6Pro", json["firmware_version"] as? String == "1.05",
              let status = json["plextor_temperature_status"] as? [String: Any],
              status["valid"] as? Bool == true, let n = status["raw_value"] as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite,
              n.doubleValue >= 0, n.doubleValue <= Double(UInt32.max),
              n.doubleValue.rounded() == n.doubleValue else { return nil }
        return n.uint32Value
    }
    var temperatureHigh: Bool { plextorThermalFlag == 255 }
    var hasWarning: Bool { temperatureHigh || attributes.contains { $0.warning } }
    var temperature: String {
        let sct = (json["ata_sct_status"] as? [String: Any])?["temperature"] as? [String: Any]
        let readings = [(json["temperature"] as? [String: Any])?["current"], nvme["temperature"], sct?["current"]]
        for reading in readings {
            guard let n = reading as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue,
                  n.doubleValue != -128 else { continue } // SCT's unknown sentinel
            return "\(n) °C"
        }
        if plextorThermalFlag == 0 { return "Normal" }
        if temperatureHigh { return "High" }
        return json["ata_sct_status"] is [String: Any] ? "Not reported" : "Unavailable"
    }
    var temperatureNoticeTitle: String { plextorThermalFlag == 0 || temperatureHigh ? "Plextor thermal status" : "Temperature not reported" }
    var temperatureUnavailableReason: String? {
        if plextorThermalFlag == 0 || temperatureHigh {
            return "PlexTool’s method reports a \(temperatureHigh ? "high" : "normal") temperature status. This is a thermal flag, not a measurement in degrees Celsius."
        }
        if json["plextor_temperature_status"] is [String: Any] {
            return "The PlexTool thermal-status request supplied no recognized reading. The drive also supplied no current temperature in degrees Celsius."
        }
        guard temperature == "Not reported" else { return nil }
        return "The drive’s firmware supplied no current temperature. Its other health readings are available."
    }
    var powerHours: String {
        let n = (json["power_on_time"] as? [String: Any])?["hours"] ?? nvme["power_on_hours"]
        return (n as? NSNumber).map { "\($0) h" } ?? "Unavailable"
    }
    private var isPlextorM6Pro: Bool {
        guard let name = model?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              name.range(of: "^PLEXTOR +PX-(128|256|512|1T)M6PRO$", options: .regularExpression) != nil else { return false }
        return true
    }
    private var plextorM6ProEraseCycles: Int? {
        guard isPlextorM6Pro else { return nil }
        let table = (json["ata_smart_attributes"] as? [String: Any])?["table"] as? [[String: Any]] ?? []
        let matches = table.filter { $0["id"] as? Int == 173 }
        guard matches.count == 1, let raw = matches[0]["raw"] as? [String: Any],
              let count = raw["value"] as? NSNumber, CFGetTypeID(count) != CFBooleanGetTypeID(),
              count.doubleValue.isFinite, count.doubleValue >= 0,
              count.doubleValue <= Double(Int32.max), count.doubleValue.rounded(.towardZero) == count.doubleValue else { return nil }
        return count.intValue
    }
    private var plextorM6ProLifeLeft: Int? {
        guard let cycles = plextorM6ProEraseCycles else { return nil }
        // PlexTool 1.3 M6P path: raw SMART 0xAD, 3,000 cycles, integer division.
        // Subtract before dividing to preserve the vendor's rounding.
        return (3000 - min(3000, cycles)) / 30
    }
    private var enduranceUsed: NSNumber? {
        if let n = nvme["percentage_used"] as? NSNumber { return n }
        // Standard ATA endurance statistics remain usable without a model preset.
        let statistics = json["ata_device_statistics"] as? [String: Any]
        for page in statistics?["pages"] as? [[String: Any]] ?? [] where page["number"] as? Int == 7 {
            for entry in page["table"] as? [[String: Any]] ?? [] where entry["offset"] as? Int == 8 {
                let flags = entry["flags"] as? [String: Any]
                if flags?["valid"] as? Bool == true, flags?["normalized"] as? Bool == true {
                    return entry["value"] as? NSNumber
                }
            }
        }
        // smartctl may guess this field from a generic normalized attribute.
        // Unknown ATA models do not provide a verified percentage this way.
        guard json["in_smartctl_database"] as? Bool == true else { return nil }
        return (json["endurance_used"] as? [String: Any])?["current_percent"] as? NSNumber
    }
    var wear: String {
        if isPlextorM6Pro { return plextorM6ProLifeLeft.map { "\($0)% left" } ?? "Unavailable" }
        guard let n = enduranceUsed,
              n.doubleValue.isFinite, n.doubleValue >= 0 else { return "Unavailable" }
        return "\(100 - Int(min(100, n.doubleValue)))% left"
    }
    var wearExplanation: String? {
        guard let cycles = plextorM6ProEraseCycles else { return nil }
        return "Plextor M6 Pro wear estimate: \(cycles) erase cycles against a 3,000-cycle budget, using PlexTool’s calculation. This estimates flash wear, not years remaining or protection against other failures."
    }
    var wearUnavailableReason: String? {
        if isPlextorM6Pro, wear == "Unavailable" {
            return "The Plextor M6 Pro erase counter (SMART 0xAD) is missing or invalid. Its remaining-life estimate cannot be calculated from the generic health score."
        }
        guard wear == "Unavailable", json["endurance_used"] != nil,
              json["in_smartctl_database"] as? Bool != true else { return nil }
        return "This ATA model has no verified remaining-endurance percentage. Its generic normalized SMART score cannot reliably be converted to life left. A score of 100 does not prove the drive is unworn."
    }
    var model: String? { json["model_name"] as? String }
    var serial: String? { json["serial_number"] as? String }
    var messages: String {
        let messages = (json["smartctl"] as? [String: Any])?["messages"] as? [[String: Any]] ?? []
        return messages.compactMap { $0["string"] as? String }.joined(separator: "\n")
    }
    var selfTestSupported: Bool {
        let cap = (json["ata_smart_data"] as? [String: Any])?["capabilities"] as? [String: Any]
        return cap?["self_tests_supported"] as? Bool == true
    }
    var testStatus: String {
        let execution = (json["ata_smart_data"] as? [String: Any])?["self_test"] as? [String: Any]
        return (execution?["status"] as? [String: Any])?["string"] as? String ?? "No execution status available"
    }
    var testRunning: Bool {
        let execution = (json["ata_smart_data"] as? [String: Any])?["self_test"] as? [String: Any]
        let value = (execution?["status"] as? [String: Any])?["value"] as? Int ?? -1
        return value >= 240 && value <= 255
    }
    var attributes: [Attribute] {
        let table = (json["ata_smart_attributes"] as? [String: Any])?["table"] as? [[String: Any]] ?? []
        if !table.isEmpty {
            return table.map { a in
                let id = a["id"] as? Int ?? 0
                let raw = a["raw"] as? [String: Any] ?? [:]
                let number = (raw["value"] as? NSNumber)?.uint64Value ?? 0
                let failed = a["when_failed"] as? String ?? ""
                let warning = (!failed.isEmpty && failed != "-") || ([5, 197, 198].contains(id) && number > 0)
                return Attribute(id: String(id), name: (a["name"] as? String ?? "Attribute \(id)").replacingOccurrences(of: "_", with: " "),
                                 value: raw["string"] as? String ?? String(number),
                                 detail: "Value \(a["value"] ?? "—")  ·  worst \(a["worst"] ?? "—")  ·  threshold \(a["thresh"] ?? "—")",
                                 warning: warning)
            }
        }
        return nvme.keys.sorted().compactMap { key in
            guard !(nvme[key] is [Any]), !(nvme[key] is [String: Any]) else { return nil }
            let n = (nvme[key] as? NSNumber)?.doubleValue ?? 0
            let warning = (["critical_warning", "media_errors"].contains(key) && n != 0) || (key == "percentage_used" && n >= 100)
            return Attribute(id: key, name: key.replacingOccurrences(of: "_", with: " ").capitalized,
                             value: String(describing: nvme[key]!), detail: "NVMe health log", warning: warning)
        }
    }
    var testRows: [String] {
        let log = json["ata_smart_self_test_log"] as? [String: Any] ?? [:]
        let standard = log["standard"] as? [String: Any] ?? [:]
        let extended = log["extended"] as? [String: Any] ?? [:]
        let table = (standard["table"] ?? extended["table"]) as? [[String: Any]] ?? []
        return table.map { row in
            let type = (row["type"] as? [String: Any])?["string"] as? String ?? "Self-test"
            let status = (row["status"] as? [String: Any])?["string"] as? String ?? "Unknown result"
            return "\(type): \(status) · \(row["lifetime_hours"] ?? "?") power-on hours"
        }
    }
}

struct Reply: Codable {
    var disk: Disk?
    var smartJSON: String?
    var exitStatus: Int32?
    var warnings: [String]
    var error: String?
}

enum Paths {
    static let support = "/Library/Application Support/SiliconSMART"
    static let helper = "/Library/PrivilegedHelperTools/io.github.delitants.SiliconSMART"
    static let modes = ["auto", "sat", "sat,12", "sat,16", "sntrealtek", "sntjmicron", "sntasmedia", "usbjmicron", "usbprolific", "usbsunplus"]
}
