// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Security

@MainActor final class DriveStore: ObservableObject {
    @Published var disks: [Disk] = []
    @Published var selection: String?
    @Published var busy = false
    @Published var status = "Discovering physical drives…"
    @Published var error: String?
    @Published var reports: [String: HealthReport] = [:]
    @Published var checked: [String: Date] = [:]
    @Published var warnings: [String] = []
    @Published var bridge = "auto"
    @Published var tab = "Overview"
    @Published var pending: String?
    @Published var showConfirmation = false
    var selected: Disk? { disks.first { $0.id == selection } }
    var report: HealthReport? { selected.flatMap { reports[$0.identity] } }
    var installed: Bool { FileManager.default.isExecutableFile(atPath: Paths.helper) }
    func refresh() {
        guard !busy else { return }
        busy = true; status = "Discovering physical drives…"; error = nil
        Task {
            do {
                let result = try await Task.detached { try Inventory.load() }.value
                disks = result
                if !result.contains(where: { $0.id == selection }) { selection = result.first?.id }
                status = "\(result.count) physical drive\(result.count == 1 ? "" : "s") connected"
            } catch { self.error = error.localizedDescription; status = "Discovery unavailable" }
            busy = false
        }
    }
    func request(_ action: String) {
        guard let disk = selected, !busy else { return }
        if disk.usb != nil || action != "read" {
            pending = action; showConfirmation = true
        } else { perform(action) }
    }
    var confirmationTitle: String {
        switch pending {
        case "short": return "Start a short self-test?"
        case "long": return "Start an extended self-test?"
        case "abort": return "Stop the drive’s self-test?"
        default: return "Check this USB drive?"
        }
    }
    var confirmationMessage: String {
        guard let disk = selected else { return "" }
        var message = "\(disk.name) · /dev/\(disk.id) · \(disk.capacity)\n\n"
        if disk.usb != nil {
            message += "Close files on this disk first. Its volumes will briefly unmount while SiliconSMART reads through the USB bridge. An administrator password is required. Previously mounted volumes will be restored; a busy disk will be left alone.\n\n"
        }
        if pending == "short" || pending == "long" {
            message += "The drive runs its own non-destructive diagnostic. It can reduce performance and may continue after this app closes. Refresh later to read the result."
        } else if pending == "abort" {
            message += "This requests cancellation of the drive’s current diagnostic. Refresh to confirm the resulting status."
        } else { message += "This reads drive health; it does not run a surface scan or erase data." }
        return message
    }
    static func shellQuote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    nonisolated static func invoke(_ args: [String], elevated: Bool) throws -> Reply {
        let result: CommandResult
        if elevated {
            guard args.count == 4 else { throw ToolError("Invalid helper request.") }
            var status: Int32 = 0
            let pointer = args[0].withCString { action in args[1].withCString { disk in
                args[2].withCString { identity in args[3].withCString { mode in
                    silicon_authorized_request(action, disk, identity, mode, &status)
                }}
            }}
            guard let pointer else {
                if status == errAuthorizationCanceled { throw ToolError("Authorization was cancelled. No check was started.") }
                if status == ETIMEDOUT { throw ToolError("The helper response timed out. Its outcome is unknown. Refresh and check the volume before retrying.") }
                let detail = status < 0 ? (SecCopyErrorMessageString(status, nil) as String? ?? "Authorization failed") : String(cString: strerror(status))
                throw ToolError("Could not run the installed helper: \(detail) (\(status)).")
            }
            defer { free(pointer) }
            result = CommandResult(data: Data(String(cString: pointer).utf8), error: "", status: 0)
        } else { result = try Command.run(Paths.helper, args, timeout: 150) }
        if let reply = try? JSONDecoder().decode(Reply.self, from: result.data) { return reply }
        if result.error.contains("-128") { throw ToolError("Authorization was cancelled. No check was started.") }
        throw ToolError(result.error.isEmpty ? "The helper returned no readable response. Refresh before retrying." : result.error)
    }
    func perform(_ action: String, elevated: Bool = false) {
        guard let disk = selected, !busy else { return }
        guard installed else { error = "Install SiliconSMART.pkg before checking drives."; return }
        busy = true; error = nil; warnings = []
        status = disk.usb != nil ? "Preparing USB access · restoring volumes when finished…" : "Reading \(disk.name)…"
        let args = [action, disk.id, disk.identity, disk.usb == nil ? "auto" : bridge]
        let root = elevated || disk.usb != nil
        Task {
            do {
                if disk.usb != nil {
                    status = "Requesting Removable Volumes access…"
                    try await Task.detached { try VolumeInventory.requestRemovableConsent(for: disk) }.value
                    status = "Reading USB health · restoring volumes when finished…"
                }
                let reply = try await Task.detached { try Self.invoke(args, elevated: root) }.value
                warnings = reply.warnings
                if let updated = reply.disk, let index = disks.firstIndex(where: { $0.id == disk.id }) {
                    disks[index] = updated; selection = updated.id
                }
                if let text = reply.smartJSON, let data = text.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let current = reply.disk ?? disk
                    let report = HealthReport(json: json, raw: data)
                    reports[current.identity] = report; checked[current.identity] = Date()
                    let exit = reply.exitStatus ?? -1
                    if exit < 0 || exit & 7 != 0 {
                        error = report.messages.isEmpty ? "The device did not provide a complete SMART report (status \(exit))." : report.messages
                    }
                    status = action == "read" ? "Check finished · \(report.status)" : "Request returned · read the self-test status to confirm"
                } else { status = "No SMART report received" }
                if let failure = reply.error { error = failure; status = "Check stopped" }
            } catch { self.error = error.localizedDescription; status = "Check stopped" }
            busy = false
        }
    }
    func export() {
        guard let report else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "SiliconSMART-\(selected?.id ?? "drive").json"
        panel.message = "The report contains drive identity, serial number and health data."
        if panel.runModal() == .OK, let url = panel.url {
            do { try report.raw.write(to: url, options: .atomic) }
            catch { self.error = error.localizedDescription }
        }
    }
}

private let accent = Color(red: 0.12, green: 0.70, blue: 0.66)

@main struct SiliconSMARTApp: App {
    @StateObject private var store = DriveStore()
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(store)
                .frame(minWidth: 1040, minHeight: 700)
                .tint(accent)
                .onAppear { if store.disks.isEmpty { store.refresh() } }
        }
        .defaultSize(width: 1180, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Drive") {
                Button("Refresh Drive List") { store.refresh() }.keyboardShortcut("r").disabled(store.busy)
                Button("Read SMART Health") { store.request("read") }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(store.busy || store.selected == nil)
                Button("Export SMART Report…") { store.export() }.keyboardShortcut("e").disabled(store.report == nil)
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var store: DriveStore
    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Image(nsImage: NSApplication.shared.applicationIconImage).resizable().scaledToFit().frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SiliconSMART").font(.headline)
                        Text("DRIVE HEALTH").font(.system(size: 9, weight: .semibold, design: .rounded)).tracking(2).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 16).padding(.top, 20)
                Text("PHYSICAL DRIVES").font(.system(size: 10, weight: .semibold)).tracking(1.5).foregroundStyle(.secondary).padding(.horizontal, 18)
                List(selection: $store.selection) {
                    ForEach(store.disks) { disk in
                        HStack(alignment: .top, spacing: 11) {
                            Image(systemName: disk.usb != nil ? "externaldrive" : "internaldrive")
                                .font(.title2).foregroundStyle(store.selection == disk.id ? accent : .secondary).padding(.top, 2)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(disk.name).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                                Text("\(disk.capacity) · \(disk.kind)").font(.system(size: 10)).foregroundStyle(.secondary)
                                HStack(spacing: 5) {
                                    Circle().fill(healthColor(store.reports[disk.identity])).frame(width: 5, height: 5)
                                    Text(store.reports[disk.identity]?.status ?? "Not checked").font(.system(size: 10)).foregroundStyle(.secondary)
                                }
                            }
                        }.padding(.vertical, 7).tag(disk.id)
                    }
                }.listStyle(.sidebar)
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 8) {
                    Label("Native Apple silicon", systemImage: "cpu").font(.system(size: 11, weight: .medium))
                    Text("Unsigned preview · 0.1.12").font(.system(size: 10)).foregroundStyle(.tertiary)
                }.padding(16)
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 320)
        } detail: {
            if let disk = store.selected {
                DriveDetail(disk: disk)
            } else {
                ContentUnavailableView("No physical drives", systemImage: "externaldrive", description: Text("Connect a drive and refresh the list."))
            }
        }
        .toolbar {
            ToolbarItemGroup {
                if store.busy { ProgressView().controlSize(.small) }
                Button { store.refresh() } label: { Label("Refresh Drives", systemImage: "arrow.clockwise") }.disabled(store.busy)
                Button { store.export() } label: { Label("Export Report", systemImage: "square.and.arrow.up") }.disabled(store.report == nil || store.busy)
            }
        }
        .confirmationDialog(store.confirmationTitle, isPresented: $store.showConfirmation, titleVisibility: .visible) {
            Button(store.pending == "read" ? "Unmount and Read SMART" : "Continue") {
                if let action = store.pending { store.perform(action) }
            }
            Button("Cancel", role: .cancel) { store.pending = nil }
        } message: { Text(store.confirmationMessage) }
        .onChange(of: store.selection) { _, _ in store.bridge = "auto" }
    }
    func healthColor(_ report: HealthReport?) -> Color {
        guard let report else { return .gray }
        if report.passed == false { return .red }
        if report.hasWarning { return .orange }
        return report.passed == true ? accent : .gray
    }
}

struct DriveDetail: View {
    @EnvironmentObject var store: DriveStore
    var disk: Disk
    var report: HealthReport? { store.report }
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .top, spacing: 18) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18).fill(accent.opacity(0.10)).frame(width: 72, height: 72)
                            Image(systemName: disk.usb == nil ? "internaldrive.fill" : "externaldrive.fill").font(.system(size: 33)).foregroundStyle(accent)
                        }
                        VStack(alignment: .leading, spacing: 7) {
                            Text(disk.isInternal ? "INTERNAL STORAGE" : "EXTERNAL STORAGE").font(.system(size: 10, weight: .semibold)).tracking(1.6).foregroundStyle(.secondary)
                            Text(report?.model ?? disk.name).font(.system(size: 26, weight: .semibold)).textSelection(.enabled)
                            Text("\(disk.capacity)  ·  \(disk.kind)  ·  /dev/\(disk.id)\(disk.isBoot ? "  ·  Startup disk" : "")")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    HStack(spacing: 12) {
                        StatCard(title: "SMART HEALTH", value: report?.status ?? "Not checked", icon: "heart.text.clipboard", tint: report?.passed == false ? .red : report?.hasWarning == true ? .orange : accent)
                        StatCard(title: "TEMPERATURE", value: report?.temperature ?? "—", icon: "thermometer.medium", tint: report?.temperatureHigh == true ? .red : .orange)
                        StatCard(title: "POWER-ON TIME", value: report?.powerHours ?? "—", icon: "clock", tint: .blue)
                        StatCard(title: "ESTIMATED LIFE LEFT", value: report?.wear ?? "—", icon: "gauge.with.dots.needle.33percent", tint: .purple)
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("A clearer view of your drive").font(.headline)
                            Text(disk.usb != nil ? "Read SMART through the enclosure’s USB bridge." : "Read health data provided by macOS and the drive.").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { store.request("read") } label: { Label("Read SMART", systemImage: "waveform.path.ecg").padding(.vertical, 3) }
                            .buttonStyle(.borderedProminent).disabled(store.busy)
                    }
                    if let reason = report?.temperatureUnavailableReason {
                        Notice(title: report?.temperatureNoticeTitle ?? "Temperature not reported", message: reason, icon: "thermometer.medium", color: .blue)
                    }
                    if let explanation = report?.wearExplanation {
                        Notice(title: "Plextor endurance estimate", message: explanation, icon: "info.circle", color: .blue)
                    }
                    if let reason = report?.wearUnavailableReason {
                        Notice(title: "Remaining endurance unavailable", message: reason, icon: "info.circle", color: .blue)
                    }
                    if let error = store.error {
                        Notice(title: "Check needs attention", message: error, icon: "exclamationmark.triangle", color: .orange)
                        if disk.usb == nil {
                            Button("Try with Administrator Authorization") { store.perform("read", elevated: true) }.disabled(store.busy)
                        }
                    }
                    ForEach(Array(store.warnings.enumerated()), id: \.offset) { _, warning in
                        Notice(title: "Device access notice", message: warning, icon: "exclamationmark.triangle", color: .orange)
                    }
                    Picker("Report", selection: $store.tab) {
                        ForEach(["Overview", "Attributes", "Self-tests", "Raw report"], id: \.self) { Text($0) }
                    }.pickerStyle(.segmented)
                    switch store.tab {
                    case "Attributes": attributes
                    case "Self-tests": tests
                    case "Raw report": raw
                    default: overview
                    }
                }.padding(28)
            }
            Divider()
            HStack(spacing: 7) {
                Circle().fill(store.busy ? .orange : accent).frame(width: 6, height: 6)
                Text(store.status).lineLimit(1)
                Spacer()
                if let date = store.checked[disk.identity] { Text(date, style: .time) }
            }.font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 22).padding(.vertical, 11)
        }
        .navigationTitle("Drive Health")
    }
    var overview: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox {
                VStack(spacing: 0) {
                    InfoRow(name: "Connection", value: disk.bus)
                    InfoRow(name: "macOS SMART status", value: disk.smartStatus)
                    InfoRow(name: "Serial number", value: report?.serial ?? "Read SMART to retrieve")
                    if let usb = disk.usb { InfoRow(name: "USB bridge", value: usb.label) }
                    InfoRow(name: "Last health check", value: store.checked[disk.identity]?.formatted(date: .abbreviated, time: .shortened) ?? "Not checked")
                }.padding(.horizontal, 10)
            } label: { Text("Drive information").font(.headline) }
            if disk.usb != nil {
                Notice(title: "USB checks briefly unmount this disk", message: "Close open files before checking. A compatible Bulk-Only bridge is required. UAS-only, RAID, multi-disk and composite enclosures are unavailable in this preview.", icon: "cable.connector", color: .blue)
                HStack {
                    Text("Bridge protocol").font(.subheadline)
                    Spacer()
                    Picker("Bridge protocol", selection: $store.bridge) {
                        ForEach(Paths.modes, id: \.self) { Text($0 == "auto" ? "Automatic (recommended)" : $0) }
                    }.labelsHidden().frame(width: 240).disabled(store.busy)
                }
            }
            Notice(title: "Understand the result", message: "A passed SMART check reports the drive’s current assessment. It does not prove every sector is readable or predict all failures. Keep a current backup. Missing data is shown as unavailable.", icon: "info.circle", color: .secondary)
        }
    }
    var attributes: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let report, !report.attributes.isEmpty {
                Text("Values come from the drive. ATA raw fields vary by manufacturer. Remaining life is an estimate based on reported wear, not a prediction of service life.").font(.subheadline).foregroundStyle(.secondary)
                ForEach(report.attributes) { item in
                    HStack(alignment: .top) {
                        Image(systemName: item.warning ? "exclamationmark.circle.fill" : "circle.fill").font(.system(size: item.warning ? 14 : 6)).foregroundStyle(item.warning ? .orange : accent).frame(width: 18).padding(.top, 4)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.system(size: 12, weight: .medium))
                            Text(item.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(item.value).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    }.padding(.vertical, 5)
                    Divider()
                }
            } else { empty("No attribute data", "Read SMART to see the health values this drive exposes.") }
        }
    }
    var tests: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Drive self-tests").font(.headline)
            Text("\(report?.testStatus ?? "Read SMART before starting a diagnostic.")").font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Button("Short Self-test") { store.request("short") }.disabled(store.busy || report?.selfTestSupported != true || report?.testRunning == true)
                Button("Extended Self-test") { store.request("long") }.disabled(store.busy || report?.selfTestSupported != true || report?.testRunning == true)
                Button("Stop Self-test") { store.request("abort") }.disabled(store.busy || report?.testRunning != true)
                Spacer()
                Button("Read Test Results") { store.request("read") }.disabled(store.busy)
            }
            if report?.selfTestSupported != true {
                Notice(title: "Self-tests are unavailable on this connection", message: "The drive must advertise self-test support through the current transport. macOS’s native NVMe interface exposes health data but does not provide the NVMe self-test command used here.", icon: "info.circle", color: .secondary)
            }
            if let rows = report?.testRows, !rows.isEmpty {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in Text(row).font(.system(size: 12)).textSelection(.enabled) }
            } else { empty("No self-test log", "A start request is not a completed test. Read results after the diagnostic has finished.") }
        }
    }
    var raw: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Complete smartmontools response").font(.headline)
            if let report {
                let pretty = (try? JSONSerialization.data(withJSONObject: report.json, options: [.prettyPrinted, .sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
                Text(pretty).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(14).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 9))
            } else { empty("No report yet", "Read SMART to view the exact device response.") }
        }
    }
    func empty(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(24).background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct StatCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String; let value: String; let icon: String; let tint: Color
    private var dark: Bool { colorScheme == .dark }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon).font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(dark ? 0.10 : 0.055), in: RoundedRectangle(cornerRadius: 8))
                Spacer()
            }
            Text(value).font(.system(size: 20, weight: .bold)).lineLimit(2).minimumScaleFactor(0.7)
            Text(title).font(.system(size: 9, weight: .bold)).tracking(0.8).foregroundStyle(.primary.opacity(0.68))
        }.frame(maxWidth: .infinity, minHeight: 84, alignment: .leading).padding(16)
            .background(LinearGradient(
                colors: dark ? [Color(white: 0.20), Color(white: 0.15)] : [Color(white: 0.97), Color(white: 0.93)],
                startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.primary.opacity(dark ? 0.24 : 0.20), lineWidth: 1))
            .shadow(color: .black.opacity(dark ? 0.16 : 0.045), radius: 5, x: 0, y: 2)
    }
}
struct InfoRow: View {
    let name: String; let value: String
    var body: some View {
        HStack { Text(name).foregroundStyle(.secondary); Spacer(); Text(value).textSelection(.enabled) }.font(.system(size: 12)).padding(.vertical, 10)
    }
}
struct Notice: View {
    let title: String; let message: String; let icon: String; let color: Color
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).font(.system(size: 17)).padding(.top, 1)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(message).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(color.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }
}
