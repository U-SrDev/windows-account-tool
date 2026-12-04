import AppKit
import Foundation
import SwiftUI

private enum Palette {
    static let background = Color(red: 0.095, green: 0.101, blue: 0.113)
    static let surface = Color(red: 0.145, green: 0.153, blue: 0.166)
    static let border = Color(red: 0.25, green: 0.26, blue: 0.28)
    static let text = Color(red: 0.96, green: 0.95, blue: 0.93)
    static let secondary = Color(red: 0.67, green: 0.68, blue: 0.70)
    static let dim = Color(red: 0.48, green: 0.49, blue: 0.51)
    static let green = Color(red: 0.52, green: 0.79, blue: 0.63)
    static let red = Color(red: 0.91, green: 0.58, blue: 0.56)
}

private enum RunGuard {
    static var active = false
    static func set(_ value: Bool) {
        active = value
        for window in NSApp.windows {
            window.standardWindowButton(.closeButton)?.isEnabled = !value
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        RunGuard.active ? .terminateCancel : .terminateNow
    }
}

private struct Drive: Identifiable, Hashable {
    let id: String
    let name: String
    let bytes: Int64
    let partition: String?
    let mount: String?
    var ready: Bool { partition != nil && mount != nil }
    var size: String { String(format: "%.2f GB", Double(bytes) / 1_000_000_000) }
    var accountRecord: String? {
        guard let mount else { return nil }
        let root = URL(fileURLWithPath: mount)
        for (file, label) in [
            ("MacAccountSetup-pending.txt", "Setup is already pending. Boot Windows or choose Undo."),
            ("MacAccountSetup-created.json", "Accounts from this tool were created. Choose Undo to remove them."),
            ("MacAccountSetup-undone.json", "A prior account operation is recorded on this drive.")
        ] {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path) {
                return label
            }
        }
        return nil
    }
}

private enum Action: String, CaseIterable, Identifiable {
    case admin = "1", user = "2", both = "3", test = "5", undo = "4", password = "6"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .admin: return "Admin only"
        case .user: return "User only"
        case .both: return "Both accounts"
        case .test: return "Test and undo"
        case .undo: return "Undo a run"
        case .password: return "Keep admin, set password"
        }
    }
    var detail: String {
        switch self {
        case .admin: return "Create local administrator “admin”."
        case .user: return "Create standard account “Test User” with no password."
        case .both: return "Create “admin” and passwordless “Test User”."
        case .test: return "Stage setup, verify it, then remove it before Windows boots."
        case .undo: return "Cancel pending setup or stage removal of accounts this tool made."
        case .password: return "Replace a pending removal with a password change at the next Windows boot."
        }
    }
    var needsAdminPassword: Bool { self == .admin || self == .both || self == .password }
}

private enum Diskutil {
    static func plist(_ arguments: [String]) throws -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = [arguments[0], "-plist"] + Array(arguments.dropFirst())
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let result = try PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) as? [String: Any] else {
            throw NSError(domain: "DriveAccounts", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read disk information."])
        }
        return result
    }

    static func scan() throws -> [Drive] {
        let listing = try plist(["list", "external"])
        let diskIDs = listing["WholeDisks"] as? [String] ?? []
        var found: [Drive] = []
        for disk in diskIDs {
            let info = try plist(["info", disk])
            if (info["Internal"] as? Bool) == true || (info["WholeDisk"] as? Bool) != true {
                continue
            }
            let name = (info["MediaName"] as? String) ?? (info["DeviceName"] as? String) ?? "External drive"
            let bytes = (info["TotalSize"] as? NSNumber)?.int64Value ?? 0
            let partitions = try plist(["list", disk])
            var windowsPartition: String?
            var windowsMount: String?
            for whole in (partitions["AllDisksAndPartitions"] as? [[String: Any]] ?? []) {
                for part in (whole["Partitions"] as? [[String: Any]] ?? []) {
                    guard let ident = part["DeviceIdentifier"] as? String else { continue }
                    let details = try plist(["info", ident])
                    guard (details["FilesystemType"] as? String) == "ntfs",
                          let mount = details["MountPoint"] as? String else { continue }
                    let hive = URL(fileURLWithPath: mount)
                        .appendingPathComponent("Windows/System32/config/SYSTEM")
                    if FileManager.default.fileExists(atPath: hive.path) {
                        windowsPartition = ident
                        windowsMount = mount
                        break
                    }
                }
                if windowsPartition != nil { break }
            }
            found.append(Drive(id: disk, name: name, bytes: bytes,
                               partition: windowsPartition, mount: windowsMount))
        }
        return found
    }
}

private final class ToolModel: ObservableObject {
    @Published var step = 0
    @Published var drives: [Drive] = []
    @Published var selectedID: String?
    @Published var scanning = false
    @Published var scanError: String?
    @Published var action: Action = .test
    @Published var useAdminPassword = false
    @Published var adminPassword = ""
    @Published var repeatPassword = ""
    @Published var completedPassword: String?
    @Published var passwordError: String?
    @Published var confirmed = false
    @Published var running = false
    @Published var result: Int32?
    @Published var lines: [String] = []
    @Published var status = "Checking the selected drive…"

    let toolDirectory: URL = {
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("windows-account-tool"),
            desktop.appendingPathComponent("Projects/windows-account-tool")
        ]
        return candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("prepare_windows_drive_direct.py").path)
        } ?? candidates[0]
    }()
    var selected: Drive? { drives.first(where: { $0.id == selectedID }) }
    var canContinue: Bool { selected?.ready == true }
    var canRunAction: Bool {
        guard let selected else { return false }
        if action == .password {
            guard let mount = selected.mount else { return false }
            return FileManager.default.fileExists(atPath: URL(fileURLWithPath: mount).appendingPathComponent("MacAccountUndo.ps1").path)
        }
        if action == .undo { return selected.accountRecord?.contains("Choose Undo") == true ||
            selected.accountRecord?.contains("choose Undo") == true }
        return selected.accountRecord == nil
    }

    func refresh() {
        scanning = true
        scanError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let found = try Diskutil.scan()
                DispatchQueue.main.async {
                    self.drives = found
                    if !found.contains(where: { $0.id == self.selectedID && $0.ready }) {
                        self.selectedID = found.filter(\.ready).count == 1
                            ? found.first(where: \.ready)?.id : nil
                    }
                    self.scanning = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.scanError = error.localizedDescription
                    self.scanning = false
                }
            }
        }
    }

    func advance() {
        if step == 0 {
            guard canContinue else { return }
            if selected?.accountRecord?.contains("Undo") == true { action = .undo }
        }
        if step == 1 && !canRunAction { return }
        if step == 1 && action.needsAdminPassword && (useAdminPassword || action == .password) {
            guard !adminPassword.isEmpty, adminPassword == repeatPassword else {
                passwordError = "Enter the same password twice."
                return
            }
            guard !adminPassword.contains("\n") && adminPassword.utf16.count <= 127 else {
                passwordError = "The password is invalid or too long."
                return
            }
        }
        passwordError = nil
        confirmed = false
        step += 1
    }

    func reset() {
        step = 0
        confirmed = false
        result = nil
        completedPassword = nil
        lines = []
        status = "Checking the selected drive…"
        refresh()
    }

    private func append(_ line: String) {
        lines.append(line)
        if line.contains("Checking direct NTFS") { status = "Checking Windows shutdown state…" }
        if line.contains("Starting the helper VM") { status = "Starting the helper VM…" }
        if line.contains("Prepared ") { status = "Preparing and verifying setup…" }
        if line.contains("Staging verified") { status = "Removing test setup…" }
        if line.contains("TEST COMPLETE") { status = "Test complete. Setup removed." }
        if line.contains("Account creation staged") { status = "Ready for the next Windows boot." }
        if line.contains("Undo staged") || line.contains("Pending setup cancelled") {
            status = "Undo prepared."
        }
        if line.contains("Stopped:") { status = "Stopped. Read the activity detail." }
    }

    func start() {
        guard confirmed, let drive = selected, drive.ready, !running else { return }
        let disk = drive.id
        let mode = action.rawValue
        let password = action.needsAdminPassword && (useAdminPassword || action == .password) ? adminPassword : ""
        repeatPassword = ""
        completedPassword = nil
        lines = []
        status = "Checking the selected drive…"
        result = nil
        running = true
        RunGuard.set(true)
        step = 3

        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [self.toolDirectory.appendingPathComponent("prepare_windows_drive_direct.py").path,
                                 "--gui", "--disk", disk, "--mode", mode, "--confirm-disk", disk]
            process.currentDirectoryURL = self.toolDirectory
            var environment = ProcessInfo.processInfo.environment
            environment["SUDO_ASKPASS"] = self.toolDirectory.appendingPathComponent("mac-askpass.command").path
            environment["PYTHONUNBUFFERED"] = "1"
            process.environment = environment
            let output = Pipe()
            let input = Pipe()
            process.standardOutput = output
            process.standardError = output
            process.standardInput = input
            do {
                try process.run()
                input.fileHandleForWriting.write(Data((password + "\n").utf8))
                try? input.fileHandleForWriting.close()
                var buffer = ""
                var complete: [String] = []
                while true {
                    let bytes = output.fileHandleForReading.availableData
                    if bytes.isEmpty { break }
                    buffer += String(decoding: bytes, as: UTF8.self)
                    while let newline = buffer.range(of: "\n") {
                        let line = String(buffer[..<newline.lowerBound])
                        buffer.removeSubrange(buffer.startIndex..<newline.upperBound)
                        complete.append(line)
                        DispatchQueue.main.async { self.append(line) }
                    }
                }
                if !buffer.isEmpty {
                    complete.append(buffer)
                    let last = buffer
                    DispatchQueue.main.async { self.append(last) }
                }
                process.waitUntilExit()
                let code = process.terminationStatus
                let log = self.toolDirectory.appendingPathComponent("last-run.log")
                try? (complete.joined(separator: "\n") + "\n").write(to: log,
                                                                atomically: true, encoding: .utf8)
                DispatchQueue.main.async {
                    self.running = false
                    RunGuard.set(false)
                    self.result = code
                    if code == 0 {
                        self.status = mode == "5" ? "Test complete. Setup removed." : "Operation complete."
                        if mode == "1" || mode == "3" || mode == "6" {
                            self.completedPassword = password.isEmpty ? "(no password)" : password
                        }
                    } else if complete.contains(where: { $0.contains("Metadata kept in Windows cache") }) {
                        self.status = "Windows cached NTFS metadata. No Windows files were written."
                    } else {
                        self.status = "Stopped. Read the activity detail."
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.append("Stopped: " + error.localizedDescription)
                    self.running = false
                    RunGuard.set(false)
                    self.result = 1
                }
            }
        }
    }
}

private struct FlatButton: View {
    let title: String
    var prominent = false
    var enabled = true
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(prominent ? Palette.background : Palette.text)
                .frame(minWidth: 100)
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(prominent ? Palette.text : Palette.surface,
                            in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .stroke(prominent ? Palette.text : Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
}

private struct ContentView: View {
    @StateObject private var model = ToolModel()
    private let stages = ["CONNECT", "CHOOSE", "REVIEW", "PROGRESS"]

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Palette.border).frame(height: 1)
            HStack(spacing: 28) {
                ForEach(0..<4, id: \.self) { index in
                    Text(String(format: "%02d  %@", index + 1, stages[index]))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(index == model.step ? Palette.text : Palette.dim)
                }
                Spacer()
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 20)
            VStack(alignment: .leading, spacing: 0) {
                switch model.step {
                case 0: connect
                case 1: choose
                case 2: review
                default: progress
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 34)
            footer
        }
        .frame(minWidth: 730, minHeight: 610)
        .background(Palette.background)
        .preferredColorScheme(.dark)
        .onAppear { model.refresh() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 20, weight: .light))
                .frame(width: 28, height: 28)
            Text("DRIVE ACCOUNTS")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .tracking(1.2)
            Spacer()
            Text("macOS  /  1.0")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Palette.dim)
        }
        .foregroundStyle(Palette.text)
        .padding(.horizontal, 34)
        .padding(.vertical, 22)
    }

    private func heading(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 30, weight: .semibold, design: .rounded))
                .foregroundStyle(Palette.text)
            Text(subtitle)
                .font(.system(size: 14))
                .foregroundStyle(Palette.secondary)
        }
        .padding(.bottom, 25)
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Connect a Windows drive",
                    subtitle: "Select the physical drive you want to prepare.")
            HStack(spacing: 8) {
                Circle().fill(model.scanning ? Palette.dim :
                    (model.drives.contains(where: \.ready) ? Palette.green : Palette.red))
                    .frame(width: 8, height: 8)
                Text(model.scanning ? "Looking for external drives…" :
                    (model.scanError ?? (model.drives.isEmpty ? "No external drive detected" :
                        (model.drives.contains(where: \.ready) ? "Windows partition found" :
                            "No mounted Windows partition found"))))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(Palette.secondary)
            }
            .padding(.bottom, 16)
            ForEach(model.drives) { drive in
                Button {
                    if drive.ready { model.selectedID = drive.id }
                } label: {
                    HStack(alignment: .center, spacing: 16) {
                        Image(systemName: model.selectedID == drive.id
                              ? "largecircle.fill.circle" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(model.selectedID == drive.id ? Palette.text : Palette.dim)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(drive.name)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Palette.text)
                            Text("\(drive.id)  ·  \(drive.size)  ·  " +
                                 (drive.ready ? "Windows on \(drive.partition!)" : "Windows partition unavailable"))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Palette.secondary)
                        }
                        Spacer()
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9)
                        .stroke(model.selectedID == drive.id ? Palette.text : Palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!drive.ready)
                .padding(.bottom, 9)
            }
            Spacer()
            Text("The app never formats a drive. It backs up the Windows registry files on this Mac before any write.")
                .font(.system(size: 12))
                .foregroundStyle(Palette.dim)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 15)
        }
    }

    private var choose: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Choose what to do",
                    subtitle: "Selected: \(model.selected?.name ?? "drive")  /  \(model.selectedID ?? "")")
            if let record = model.selected?.accountRecord {
                Text(record)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.green)
                    .padding(.bottom, 14)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Action.allCases) { action in
                        Button {
                            model.action = action
                            model.passwordError = nil
                            if !action.needsAdminPassword {
                                model.adminPassword = ""
                                model.repeatPassword = ""
                                model.useAdminPassword = false
                            }
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: model.action == action ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 17))
                                    .foregroundStyle(model.action == action ? Palette.text : Palette.dim)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(action.title)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Palette.text)
                                    Text(action.detail)
                                        .font(.system(size: 11))
                                        .foregroundStyle(Palette.secondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8)
                                .stroke(model.action == action ? Palette.text : Palette.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 7)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.visible)
            if model.action.needsAdminPassword {
                Toggle("Set a password for admin", isOn: $model.useAdminPassword)
                    .toggleStyle(.checkbox)
                    .disabled(model.action == .password)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.text)
                    .padding(.top, 10)
                if model.useAdminPassword || model.action == .password {
                    HStack(spacing: 12) {
                        SecureField("Password", text: $model.adminPassword)
                        SecureField("Confirm password", text: $model.repeatPassword)
                    }
                    .textFieldStyle(.roundedBorder)
                    .padding(.top, 8)
                }
            }
            if let error = model.passwordError {
                Text(error).font(.system(size: 11)).foregroundStyle(Palette.red).padding(.top, 7)
            }
            Spacer(minLength: 0)
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Review the operation", subtitle: "Check the exact drive and action before starting.")
            VStack(spacing: 15) {
                summaryRow("DRIVE", "\(model.selected?.name ?? "")  ·  \(model.selectedID ?? "")  ·  \(model.selected?.size ?? "")")
                summaryRow("WINDOWS", model.selected?.partition ?? "")
                summaryRow("ACTION", model.action.title)
                summaryRow("ADMIN PASSWORD", model.action.needsAdminPassword
                           ? ((model.useAdminPassword || model.action == .password) ? "Set" : "None") : "Not applicable")
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Palette.border, lineWidth: 1))
            .padding(.bottom, 21)
            Text("The app saves small Windows registry backups. If Windows left the NTFS journal unclean, it resets that journal before writing. This may discard changes Windows had not fully saved; keep an existing drive backup available for recovery.")
                .font(.system(size: 13))
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.action == .test
                 ? "Test mode removes its setup before Windows boots. It creates no account."
                 : "Account changes run only when this drive next boots in Windows.")
                .font(.system(size: 12))
                .foregroundStyle(model.action == .test ? Palette.green : Palette.secondary)
                .padding(.top, 13)
            if model.action.needsAdminPassword && (model.useAdminPassword || model.action == .password) {
                Text("The admin password stays recoverably encoded in a setup file on the drive until its first Windows boot.")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.red)
                    .padding(.top, 10)
            }
            Toggle("I checked that the target is \(model.selectedID ?? "the selected drive").",
                   isOn: $model.confirmed)
                .toggleStyle(.checkbox)
                .font(.system(size: 13))
                .foregroundStyle(Palette.text)
                .padding(.top, 33)
            Spacer()
        }
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(label)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Palette.dim)
                .frame(width: 150, alignment: .leading)
            Text(value)
                .font(.system(size: 13))
                .foregroundStyle(Palette.text)
            Spacer()
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(model.running ? "Working on the drive" :
                    (model.result == 0 ? "Finished" : "Stopped"),
                    subtitle: model.status)
            VStack(alignment: .leading, spacing: 10) {
                if model.result == 0 && model.completedPassword != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("LOGIN DETAILS")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Palette.dim)
                        summaryRow("USERNAME", ".\\admin")
                        summaryRow("PASSWORD", model.completedPassword ?? "")
                        Text("These details are for the next Windows boot. Keep the password private.")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.dim)
                    }
                    .padding(14)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
                }
                Text("ACTIVITY")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Palette.dim)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 7) {
                            ForEach(Array(model.lines.enumerated()), id: \.offset) { index, line in
                                Text(line.isEmpty ? " " : line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(line.contains("Stopped:") ? Palette.red : Palette.text)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                    }
                    .onChange(of: model.lines.count) { _, count in
                        if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Palette.border, lineWidth: 1))
            .padding(.bottom, 18)
        }
    }

    private var footer: some View {
        HStack {
            switch model.step {
            case 0:
                FlatButton(title: "Refresh", action: model.refresh)
                Spacer()
                FlatButton(title: "Continue  →", prominent: true,
                           enabled: model.canContinue, action: model.advance)
            case 1:
                FlatButton(title: "Back") { model.step = 0 }
                Spacer()
                FlatButton(title: "Continue  →", prominent: true,
                           enabled: model.canRunAction, action: model.advance)
            case 2:
                FlatButton(title: "Back") { model.step = 1 }
                Spacer()
                FlatButton(title: "Start  →", prominent: true,
                           enabled: model.confirmed, action: model.start)
            default:
                if model.running {
                    Text("Keep the drive connected until this operation finishes.")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.dim)
                    Spacer()
                    ProgressView().controlSize(.small)
                } else {
                    FlatButton(title: "Open log") {
                        NSWorkspace.shared.open(model.toolDirectory.appendingPathComponent("last-run.log"))
                    }
                    Spacer()
                    FlatButton(title: "Start over", prominent: true, action: model.reset)
                }
            }
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 22)
        .background(Palette.background)
        .overlay(alignment: .top) { Rectangle().fill(Palette.border).frame(height: 1) }
    }
}

@main
private struct DriveAccountsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    var body: some Scene {
        WindowGroup("Windows Drive Accounts") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
