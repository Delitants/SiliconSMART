// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Darwin

enum Helper {
    static func trustedFile(_ path: String) throws {
        var current = URL(fileURLWithPath: path)
        while current.path != "/" {
            let info = try FileManager.default.attributesOfItem(atPath: current.path)
            guard info[.type] as? FileAttributeType != .typeSymbolicLink,
                  (info[.ownerAccountID] as? NSNumber)?.intValue == 0,
                  ((info[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o022 == 0 else {
                throw ToolError("The installed helper has unsafe ownership or permissions. Reinstall SiliconSMART.pkg.")
            }
            current.deleteLastPathComponent()
        }
    }
    struct MountedVolume {
        let uuid: String
        let mountPoint: String
    }
    static func mountedVolumes(on disk: Disk) throws -> [MountedVolume] {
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
            let p = try Command.plist(["info", "-plist", source])
            let parent = p["ParentWholeDisk"] as? String ?? ""
            let stores = (p["APFSPhysicalStores"] as? [[String: Any]] ?? []).compactMap { $0["APFSPhysicalStore"] as? String }
            let matches = parent == disk.id || stores.contains { $0 == disk.id || $0.hasPrefix(disk.id + "s") }
            guard matches else { continue }
            guard let uuid = p["VolumeUUID"] as? String ?? p["DiskUUID"] as? String,
                  let point = p["MountPoint"] as? String, !point.isEmpty else {
                throw ToolError("Cannot safely identify a mounted volume for restoration.")
            }
            guard point != "/", !point.hasPrefix("/System/") else { throw ToolError("The selected disk contains a system volume.") }
            volumes.append(MountedVolume(uuid: uuid, mountPoint: point))
        }
        return volumes
    }
    static func run(action: String, selected: Disk, mode: String) throws -> Reply {
        guard ["read", "short", "long", "abort"].contains(action), Paths.modes.contains(mode) else { throw ToolError("Unsupported operation.") }
        let backend = Paths.support + "/smartctl"
        if geteuid() == 0 {
            try trustedFile(Paths.helper)
            try trustedFile(backend)
            try trustedFile(Paths.support + "/libusb-1.0.0.dylib")
        }
        var disks = try Inventory.load()
        guard let disk = disks.first(where: { $0.id == selected.id && $0.identity == selected.identity }) else {
            throw ToolError("The selected disk changed. Refresh the drive list before continuing.")
        }
        var warnings: [String] = []
        var restore: [MountedVolume] = []
        var usbTouched = false
        var result: CommandResult?
        var operationError: String?
        if disk.usb != nil {
            guard geteuid() == 0 else { throw ToolError("This USB check needs administrator authorization.") }
            guard !disk.isInternal, !disk.isBoot else { throw ToolError("USB capture is refused for internal or startup disks.") }
            guard disks.filter({ $0.usb?.location == disk.usb?.location }).count == 1 else {
                throw ToolError("This enclosure exposes several physical disks. Direct USB checks are unavailable for it.")
            }
            restore = try mountedVolumes(on: disk)
        } else if mode != "auto" {
            throw ToolError("Bridge overrides apply only to USB disks.")
        }
        do {
            if disk.usb != nil {
                // Include partial unmounts in cleanup, and never force a busy disk offline.
                usbTouched = true
                let unmount = try Command.run("/usr/sbin/diskutil", ["unmountDisk", disk.id])
                guard unmount.status == 0 else {
                    throw ToolError("macOS could not safely unmount this disk. Close files on it first.\n" + String(decoding: unmount.data, as: UTF8.self))
                }
                guard try mountedVolumes(on: disk).isEmpty else { throw ToolError("A volume is still mounted; USB access stopped.") }
                // Do not trust a BSD name following an unmount or concurrent hotplug.
                guard try Inventory.load().contains(where: { $0.id == disk.id && $0.identity == disk.identity }) else {
                    throw ToolError("The disk changed during preparation; access stopped.")
                }
            }
            // Apple's NVMe user client cannot read the error log requested by -a.
            // Request only the supported health/identity pages on native NVMe.
            let nativeNVMe = disk.usb == nil && (disk.bus == "Apple Fabric" || disk.bus == "PCI-Express" || disk.bus.contains("NVMe"))
            var args = nativeNVMe ? ["-j", "-i", "-H", "-A"] : ["-j", "-a"]
            if mode != "auto" { args += ["-d", mode] }
            if action == "short" || action == "long" { args += ["-t", action] }
            if action == "abort" { args += ["-X"] }
            args.append("/dev/" + disk.id)
            result = try Command.run(backend, args, timeout: 120)
        } catch { operationError = error.localizedDescription }
        if usbTouched {
            // The transport releases its capture before exiting. Wait for macOS to enumerate it.
            var found: Disk?
            for _ in 0..<20 {
                disks = (try? Inventory.load()) ?? []
                found = disks.first { candidate in
                    candidate.usb?.location == disk.usb?.location && candidate.usb?.serial == disk.usb?.serial &&
                    candidate.size == disk.size && candidate.name == disk.name
                }
                if found != nil { break }
                Thread.sleep(forTimeInterval: 0.5)
            }
            if found == nil {
                warnings.append("macOS has not rediscovered this enclosure. Reconnect it, then refresh. No check was retried.")
            } else {
                for volume in restore {
                    do {
                        let current = try Command.plist(["info", "-plist", volume.uuid])
                        let currentMount = current["MountPoint"] as? String ?? ""
                        if currentMount == volume.mountPoint { continue }
                        guard currentMount.isEmpty else {
                            warnings.append("A volume remounted at a different location: \(currentMount).")
                            continue
                        }
                        let mount = try Command.run("/usr/sbin/diskutil", ["mount", "-mountPoint", volume.mountPoint, volume.uuid])
                        guard mount.status == 0 else { throw ToolError(String(decoding: mount.data, as: UTF8.self) + mount.error) }
                        let check = try Command.plist(["info", "-plist", volume.uuid])
                        guard check["MountPoint"] as? String == volume.mountPoint else { throw ToolError("Mount readback did not match.") }
                    } catch { warnings.append("Could not restore \(volume.mountPoint): \(error.localizedDescription)") }
                }
            }
        }
        if let result, !result.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { warnings.append(result.error) }
        let updated = ((try? Inventory.load()) ?? []).first {
            disk.usb == nil ? $0.identity == disk.identity :
            $0.usb?.location == disk.usb?.location && $0.usb?.serial == disk.usb?.serial && $0.size == disk.size && $0.name == disk.name
        }
        return Reply(disk: updated ?? disk, smartJSON: result.map { String(decoding: $0.data, as: UTF8.self) },
                     exitStatus: result?.status, warnings: warnings, error: operationError)
    }
}

@main struct HelperMain {
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["inventory"] {
                FileHandle.standardOutput.write(try JSONEncoder().encode(Inventory.load()))
                return
            }
            guard args.count == 4, Inventory.validDisk(args[1]), args[2].count == 64,
                  args[2].allSatisfy({ $0.isHexDigit }), Paths.modes.contains(args[3]),
                  ["read", "short", "long", "abort"].contains(args[0]) else { throw ToolError("Invalid helper request.") }
            guard let selected = try Inventory.load().first(where: { $0.id == args[1] && $0.identity == args[2] }) else {
                throw ToolError("Drive identity changed. Refresh before continuing.")
            }
            let reply = try Helper.run(action: args[0], selected: selected, mode: args[3])
            FileHandle.standardOutput.write(try JSONEncoder().encode(reply))
        } catch {
            let reply = Reply(warnings: [], error: error.localizedDescription)
            if let data = try? JSONEncoder().encode(reply) { FileHandle.standardOutput.write(data) }
            exit(1)
        }
    }
}
